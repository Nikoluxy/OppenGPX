import CoreGraphics
import Foundation

// UI state layer tests (OppenGPX/State): province catalog and search, overview map data,
// drawing model (strokes, undo/redo, templates, validation), app model (wizard rules, size snapping,
// persistence, data loading), province cache, and the localization checks of the String Catalog.
// Uses `expect` from main.swift. Needs only the packs in OppenGPX/Resources/Routing (the catalog and the
// sources are found relative to it).

private func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }
private func pt(_ x: Double, _ y: Double) -> ShapePoint { ShapePoint(x: x, y: y) }

@MainActor
func runUIStateTests(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry],
                     routingDirectory: URL, quick: Bool) async throws {
    print("--- UI state layer ---")
    testTextFolding()
    testCatalogSearch(provinces)
    try testMapData(store: store, provinces: provinces)
    testViewport()
    testDrawingModel()
    testDrawingValidation()
    testPreviewPolylines()
    testSelectionPersistence(provinces)
    await testAppModel(provinces: provinces, routingDirectory: routingDirectory)
    try await testProvinceCache(routingDirectory: routingDirectory, provinces: provinces)
    testMessagesAndLocalization(routingDirectory: routingDirectory)
    testQualityAndDurations()
    testMapCameraAndMetrics()
    try await testMatchRun(routingDirectory: routingDirectory, quick: quick)
    try testRoadMapIndex(store: store, quick: quick)
    testMapStyle()
    testRouteOverRoads()
    try await testRoadTiles(routingDirectory: routingDirectory)
    try await testMapCoverage(routingDirectory: routingDirectory, quick: quick)
    try await testResultsBrowser(routingDirectory: routingDirectory)
    testTextModel()
    await testWriteMode(routingDirectory: routingDirectory)
}

// MARK: - Search

private func testTextFolding() {
    expect(TextFolding.fold("İstanbul") == "istanbul", "İstanbul should fold to istanbul")
    expect(TextFolding.fold("ISTANBUL") == "istanbul", "ISTANBUL should fold to istanbul")
    expect(TextFolding.fold("Kırklareli") == "kirklareli", "Kırklareli should fold to kirklareli")
    expect(TextFolding.fold("Iğdır") == "igdir", "Iğdır should fold to igdir")
    expect(TextFolding.fold("Hakkâri") == "hakkari", "Hakkâri should fold to hakkari")
    expect(TextFolding.fold("Şanlıurfa Çorum Gümüşhane Muğla Ağrı") == "sanliurfa corum gumushane mugla agri",
           "Turkish letters should fold to ASCII")
    print("PASS text folding: Turkish dotted/dotless i, circumflex, cedilla, breve, umlaut")
}

private func testCatalogSearch(_ entries: [ProvinceManifestEntry]) {
    let catalog = ProvinceCatalog(entries: entries.shuffled())
    expect(catalog.provinces.count == entries.count, "catalog should hold every manifest province")
    expect(catalog.provinces.map(\.plate) == catalog.provinces.map(\.plate).sorted(), "catalog should be ordered by plate")
    expect(catalog.provinces.first?.plateText == "01" || entries.count < 81, "plate text is zero padded")
    expect(catalog.province(code: "TR-34")?.nameTr == "İstanbul", "lookup by code")
    expect(catalog.province(code: "TR-99") == nil, "unknown code")

    func codes(_ query: String) -> [String] { catalog.search(query).map(\.code) }
    expect(codes("istanbul").first == "TR-34", "'istanbul' should find İstanbul")
    expect(codes("İSTANBUL").first == "TR-34", "'İSTANBUL' should find İstanbul")
    expect(codes("kirklareli") == ["TR-39"], "'kirklareli' should find only Kırklareli, got \(codes("kirklareli"))")
    expect(codes("Kırklareli") == ["TR-39"], "'Kırklareli' should find Kırklareli")
    expect(codes("bingol") == ["TR-12"], "'bingol' should find Bingöl")
    expect(codes("igdir") == ["TR-76"], "'igdir' should find Iğdır")
    expect(codes("hakkari") == ["TR-30"], "'hakkari' should find Hakkâri")
    expect(codes("sanliurfa") == ["TR-63"], "'sanliurfa' should find Şanlıurfa")
    expect(codes("34") == ["TR-34"], "plate '34' should find only İstanbul, got \(codes("34"))")
    expect(codes("06") == ["TR-06"], "plate '06' should find Ankara, got \(codes("06"))")
    expect(codes("6").first == "TR-06", "plate '6' ranks Ankara first")
    expect(codes("ankara") == ["TR-06"], "'ankara' should find Ankara")
    expect(codes("zzzz").isEmpty, "no match for gibberish")
    expect(codes("  ").count == entries.count && codes("").count == entries.count, "empty query lists everything")
    expect(codes("ist").first == "TR-34", "prefix matches rank first")
    expect(Set(codes("kars")).contains("TR-36"), "'kars' finds Kars")
    expect(codes("istanbul ").first == "TR-34", "trailing space ignored")
    print("PASS catalog search: diacritic/case-insensitive names, plates, ordering, empty query")
}

// MARK: - Map data

private func testMapData(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry]) throws {
    let start = DispatchTime.now().uptimeNanoseconds
    let map = TurkeyMapData.load(entries: provinces, store: store)
    let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    expect(map.failedCodes.isEmpty, "every outline should load, failed: \(map.failedCodes)")
    expect(map.outlines.count == provinces.count, "one outline per province")
    expect(map.bounds.width > 5 && map.bounds.height > 2, "Turkey spans several degrees: \(map.bounds)")
    expect(map.outlines.allSatisfy { !$0.polygons.isEmpty && $0.polygons.allSatisfy { !($0.first ?? []).isEmpty } },
           "every outline has polygons with an outer ring")

    // Well-known places land in the right province; the sea does not.
    func code(_ latitude: Double, _ longitude: Double) -> String? {
        map.provinceCode(at: TurkeyMapData.project(GeoPoint(latitude: latitude, longitude: longitude)))
    }
    let places: [(String, Double, Double, String?)] = [
        ("Istanbul", 41.0082, 28.9784, "TR-34"), ("Ankara", 39.9334, 32.8597, "TR-06"),
        ("Kirklareli", 41.7351, 27.2252, "TR-39"), ("Bingol", 38.8855, 40.4983, "TR-12"),
        ("Izmir", 38.4237, 27.1428, "TR-35"), ("Black Sea", 43.0, 35.0, nil), ("Mediterranean", 35.0, 33.0, nil),
    ]
    if provinces.count >= 81 {
        for (name, latitude, longitude, expected) in places {
            expect(code(latitude, longitude) == expected, "\(name): expected \(expected ?? "nil"), got \(code(latitude, longitude) ?? "nil")")
        }
        // Every province contains a point of its own (middle of the widest horizontal chord through its centre).
        for outline in map.outlines {
            guard let interior = interiorPoint(of: outline) else { fail("no interior point for \(outline.code)") }
            expect(outline.contains(interior), "\(outline.code) should contain its own interior point")
            expect(map.outline(code: outline.code)?.code == outline.code, "outline lookup")
        }
    }

    // A pack directory with only two packs: the others are reported, the two still load.
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-map-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    for entry in provinces where entry.code == "TR-39" || entry.code == "TR-12" {
        try FileManager.default.copyItem(at: store.directory.appendingPathComponent(entry.file),
                                         to: temporary.appendingPathComponent(entry.file))
    }
    let partial = TurkeyMapData.load(entries: provinces, store: BundledProvincePackStore(directory: temporary))
    expect(partial.outlines.count == 2 && partial.failedCodes.count == provinces.count - 2,
           "partial load: \(partial.outlines.count) loaded, \(partial.failedCodes.count) failed")
    print(String(format: "PASS map data: %d outlines from boundary sections in %.1f ms, landmark hit tests, partial load", map.outlines.count, milliseconds))
}

/// The middle of the widest horizontal chord through the centre of the outline's bounds.
private func interiorPoint(of outline: ProvinceOutline) -> CGPoint? {
    var best: CGPoint?
    var bestWidth = 0.0
    for fraction in [0.5, 0.4, 0.6, 0.3, 0.7] {
        let y = outline.bounds.minY + outline.bounds.height * fraction
        for polygon in outline.polygons {
            guard let ring = polygon.first else { continue }
            var crossings: [Double] = []
            var previous = ring[ring.count - 1]
            for current in ring {
                if (current.y > y) != (previous.y > y) {
                    crossings.append(Double((previous.x - current.x) * (y - current.y) / (previous.y - current.y) + current.x))
                }
                previous = current
            }
            crossings.sort()
            var index = 0
            while index + 1 < crossings.count {
                let width = crossings[index + 1] - crossings[index]
                let candidate = CGPoint(x: (crossings[index] + crossings[index + 1]) / 2, y: y)
                if width > bestWidth, outline.contains(candidate) { bestWidth = width; best = candidate }
                index += 2
            }
        }
    }
    return best
}

private func testViewport() {
    let bounds = CGRect(x: -3, y: -1, width: 6, height: 2)
    let viewport = MapViewport(bounds: bounds, size: CGSize(width: 612, height: 400), padding: 6)
    expect(near(Double(viewport.scale), 100, 1e-9), "scale fits the width: \(viewport.scale)")
    let corner = viewport.viewPoint(fromMap: CGPoint(x: bounds.minX, y: bounds.minY))
    expect(near(Double(corner.x), 6, 1e-9) && near(Double(corner.y), 100, 1e-9), "bounds corner maps inside the padding: \(corner)")
    let back = viewport.mapPoint(fromView: viewport.viewPoint(fromMap: CGPoint(x: 1.25, y: -0.5)))
    expect(near(Double(back.x), 1.25) && near(Double(back.y), -0.5), "view <-> map round trip")
    let empty = MapViewport(bounds: .zero, size: CGSize(width: 100, height: 100), padding: 10)
    expect(empty.scale == 1, "an empty map does not divide by zero")
    print("PASS map viewport: fit, padding, round trip, empty bounds")
}

// MARK: - Drawing

@MainActor
private func stroke(_ drawing: DrawingModel, _ points: [ShapePoint]) {
    drawing.beginStroke(at: points[0])
    for point in points.dropFirst().dropLast() { drawing.extendStroke(to: point) }
    drawing.endStroke(at: points.last)
}

private func circlePoints(center: ShapePoint = pt(0.5, 0.5), radius: Double = 0.3, steps: Int = 60) -> [ShapePoint] {
    (0...steps).map { index in
        let angle = 2 * Double.pi * Double(index) / Double(steps)
        return pt(center.x + radius * cos(angle), center.y + radius * sin(angle))
    }
}

/// A drawing model whose undo steps go to a fresh `UndoManager` (as the window's manager does in the app).
@MainActor
private func makeDrawing() -> (drawing: DrawingModel, manager: UndoManager) {
    let manager = UndoManager()
    // No run loop turns in the test harness: groups opened implicitly per event would never close and would merge
    // later actions into the first one. The model groups each action itself; the app's window manager keeps
    // groupsByEvent (its run loop closes the implicit event groups that the text field editor relies on).
    manager.groupsByEvent = false
    let drawing = DrawingModel()
    drawing.attach(undoManager: manager)
    return (drawing, manager)
}

@MainActor
private func testDrawingModel() {
    let (drawing, manager) = makeDrawing()
    expect(drawing.validation == .empty && !drawing.hasContent && !drawing.canUndo && !drawing.canRedo, "new drawing is empty")

    // A tap is not a stroke.
    drawing.beginStroke(at: pt(0.4, 0.4))
    expect(drawing.isDrawing && drawing.hasContent, "a stroke in progress counts as content")
    drawing.endStroke()
    expect(drawing.strokes.isEmpty && !drawing.canUndo, "a tap is discarded and is not an undo step")

    // Points outside the board are clamped; near-duplicates are dropped.
    drawing.beginStroke(at: pt(-0.5, 0.5))
    drawing.extendStroke(to: pt(-0.5, 0.5))
    drawing.extendStroke(to: pt(1.7, 0.5))
    drawing.endStroke()
    expect(drawing.strokes.count == 1, "a stroke across the board is committed")
    expect(drawing.strokes[0].count == 2, "duplicate points are dropped: \(drawing.strokes[0].count)")
    expect(drawing.strokes[0][0] == pt(0, 0.5) && drawing.strokes[0][1] == pt(1, 0.5), "points are clamped to 0...1")
    expect(drawing.canUndo && !drawing.canRedo, "committing a stroke records an undo step")

    // Undo, redo, and redo being cleared by a new stroke.
    drawing.undo()
    expect(drawing.strokes.isEmpty && !drawing.canUndo && drawing.canRedo, "undo removes the last stroke")
    drawing.redo()
    expect(drawing.strokes.count == 1 && drawing.canUndo && !drawing.canRedo, "redo restores it")
    stroke(drawing, circlePoints())
    stroke(drawing, circlePoints(radius: 0.1))
    expect(drawing.strokes.count == 3, "multiple strokes")
    drawing.undo()
    drawing.undo()
    expect(drawing.strokes.count == 1 && drawing.canRedo, "two undos")
    stroke(drawing, circlePoints(radius: 0.2))
    expect(!drawing.canRedo && drawing.strokes.count == 2, "a new stroke clears the redo history")

    // Undo is blocked while drawing.
    drawing.beginStroke(at: pt(0.2, 0.2))
    drawing.extendStroke(to: pt(0.3, 0.3))
    expect(!drawing.canUndo, "no undo while a stroke is in progress")
    drawing.cancelStroke()
    expect(!drawing.isDrawing && drawing.strokes.count == 2, "cancelling drops the stroke in progress")

    // Clear is one undoable step.
    drawing.clear()
    expect(drawing.strokes.isEmpty && drawing.validation == .empty, "clear empties the board")
    drawing.undo()
    expect(drawing.strokes.count == 2, "clear is undoable")
    drawing.clear()
    drawing.clear()
    drawing.undo()
    expect(drawing.strokes.count == 2, "clearing an empty board adds no undo step")

    // Templates replace the drawing and are undoable; a stroke afterwards makes it freehand.
    for template in ShapeTemplate.allCases {
        drawing.applyTemplate(template)
        expect(drawing.template == template && drawing.normalizedShape != nil, "\(template) is valid")
        expect(drawing.strokes == template.strokes, "\(template) strokes are the template outline")
    }
    expect(drawing.template == .star, "the loop ends on the last template")
    // Re-applying the same template adds no undo step: one undo returns to the previous template.
    drawing.applyTemplate(.star)
    drawing.undo()
    expect(drawing.template == .triangle, "re-applying a template adds no step (one undo gives the previous template, got \(String(describing: drawing.template)))")
    let (single, singleManager) = makeDrawing()   // the model holds its manager weakly: keep it alive
    single.applyTemplate(.heart)
    single.applyTemplate(.heart)
    single.undo()
    expect(single.strokes.isEmpty && !single.canUndo, "two applies of one template are a single undo step")
    withExtendedLifetime(singleManager) {}
    drawing.applyTemplate(.heart)
    stroke(drawing, circlePoints(radius: 0.05))
    expect(drawing.template == nil && drawing.strokes.count == 2, "drawing on a template makes it freehand")
    drawing.undo()
    expect(drawing.template == .heart && drawing.strokes == ShapeTemplate.heart.strokes, "undo restores the template")

    // The history is bounded.
    let (bounded, boundedManager) = makeDrawing()
    for index in 0..<(DrawingModel.historyLimit + 20) {
        stroke(bounded, [pt(0.1, 0.1 + Double(index % 50) * 0.01), pt(0.9, 0.5)])
    }
    var undone = 0
    while bounded.canUndo { bounded.undo(); undone += 1 }
    expect(undone == DrawingModel.historyLimit, "history limited to \(DrawingModel.historyLimit), undone \(undone)")
    withExtendedLifetime(boundedManager) {}

    // Grouping: each action opens and closes its own nested group, so with the window manager's groupsByEvent = true two actions
    // in two events are two undo steps. That depends on the run loop closing the manager's event groups, so it is verified in
    // the real window by the debug self-test (two strokes, Cmd+Z removes one at a time); the unit tests above use
    // groupsByEvent = false and assert the same one-action-per-step behaviour deterministically.

    // Without an attached manager nothing is undoable, and editing still works.
    let bare = DrawingModel()
    stroke(bare, circlePoints())
    expect(bare.strokes.count == 1 && !bare.canUndo && !bare.canRedo, "no undo without a manager")
    bare.undo()
    expect(bare.strokes.count == 1, "undo without a manager does nothing")

    // Action names reach the manager (the Edit menu shows them): the localizer maps the catalog key.
    let (named, namedManager) = makeDrawing()
    stroke(named, circlePoints())
    expect(namedManager.undoActionName == DrawingAction.addStroke.catalogKey, "stroke action name: \(namedManager.undoActionName)")
    named.applyTemplate(.star)
    expect(namedManager.undoActionName == DrawingAction.applyTemplate.catalogKey, "template action name")
    named.clear()
    expect(namedManager.undoActionName == DrawingAction.clear.catalogKey, "clear action name")
    named.undo()
    expect(namedManager.redoActionName == DrawingAction.clear.catalogKey, "redo keeps the action name")
    expect(named.template == .star, "undo of clear restores the template")
    // Undoing through the manager directly (what the Edit menu does) updates the model and the revision.
    let revision = named.historyRevision
    namedManager.undo()
    expect(named.template == nil && named.strokes.count == 1, "manager.undo undoes the template")
    expect(named.historyRevision != revision, "the history revision changes so views refresh")
    manager.removeAllActions()
    expect(!drawing.canUndo, "an emptied manager leaves nothing to undo")
    print("PASS drawing model: taps, clamping, duplicates, undo/redo via UndoManager (names, grouping, revision), clear, templates, history limit")
}

@MainActor
private func testDrawingValidation() {
    func error(_ points: [ShapePoint]) -> ShapeError? {
        let drawing = DrawingModel()
        stroke(drawing, points)
        return drawing.validationError
    }
    // A straight two-point line has too few points; a tiny stroke is degenerate.
    if case .tooFewPoints = error([pt(0.1, 0.1), pt(0.9, 0.7)]) {} else { fail("two-point line should be tooFewPoints") }
    if case .degenerateSize = error([pt(0.5, 0.5), pt(0.505, 0.5)]) {} else { fail("tiny stroke should be degenerateSize") }
    let drawing = DrawingModel()
    expect(drawing.validationError == nil && drawing.normalizedShape == nil, "an empty board has no error and no shape")
    stroke(drawing, circlePoints())
    expect(drawing.validationError == nil && drawing.normalizedShape != nil, "a circle is valid")
    expect(drawing.normalizedShape?.isClosed == true, "a drawn circle is closed")
    // Too many strokes.
    let scribble = DrawingModel()
    for index in 0..<60 {
        let y = 0.02 + Double(index) * 0.016
        stroke(scribble, [pt(0.1, y), pt(0.5, y + 0.007), pt(0.9, y)])
    }
    if case .tooManyStrokes = scribble.validationError {} else { fail("60 strokes should be tooManyStrokes: \(String(describing: scribble.validation))") }
    print("PASS drawing validation: tooFewPoints, degenerateSize, tooManyStrokes, valid circle")
}

@MainActor
private func testPreviewPolylines() {
    let drawing = DrawingModel()
    expect(drawing.previewPolylines.isEmpty, "no preview for an empty board")
    drawing.applyTemplate(.circle)
    let polylines = drawing.previewPolylines
    expect(polylines.count == 1, "one polyline for a single stroke")
    let xs = polylines[0].map(\.x), ys = polylines[0].map(\.y)
    let raw = ShapeTemplate.circle.strokes[0]
    let rawXs = raw.map(\.x), rawYs = raw.map(\.y)
    expect(near(xs.min()!, rawXs.min()!, 0.01) && near(xs.max()!, rawXs.max()!, 0.01), "preview spans the drawing horizontally")
    expect(near(ys.min()!, rawYs.min()!, 0.01) && near(ys.max()!, rawYs.max()!, 0.01), "preview spans the drawing vertically (y not flipped)")

    // Two separate strokes: the connector between them is not drawn.
    let two = DrawingModel()
    stroke(two, [pt(0.1, 0.1), pt(0.3, 0.2), pt(0.5, 0.1)])
    stroke(two, [pt(0.6, 0.8), pt(0.8, 0.9), pt(0.9, 0.8)])
    expect(two.normalizedShape?.hasJumps == true, "two separate strokes give a connector")
    expect(two.previewPolylines.count == 2, "preview is split at the connector: \(two.previewPolylines.count)")
    print("PASS preview overlay: board coordinates, orientation, split at connectors")
}

// MARK: - Selection and app model

@MainActor
private func testSelectionPersistence(_ entries: [ProvinceManifestEntry]) {
    let suite = "ogpx.tests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { fail("cannot create a test UserDefaults suite") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let catalog = ProvinceCatalog(entries: entries)

    let first = ProvinceSelectionModel(catalog: catalog, defaults: defaults)
    expect(first.selected == nil, "nothing is remembered at first")
    first.select("TR-39")
    expect(first.selected?.nameTr == "Kırklareli", "selection by code")
    first.select("TR-99")
    expect(first.selectedCode == "TR-39", "unknown codes are ignored")
    first.query = "kirklareli"
    expect(first.filtered.map(\.code) == ["TR-39"], "filtered follows the query")
    first.query = "ankara"
    first.selectFirstMatch()
    expect(first.selectedCode == "TR-06", "Return in the search selects the first match")

    let second = ProvinceSelectionModel(catalog: catalog, defaults: defaults)
    expect(second.selectedCode == "TR-06", "the last selection is remembered")
    let late = ProvinceSelectionModel(catalog: .empty, defaults: defaults)
    expect(late.selected == nil, "without a catalog nothing is selected")
    late.setCatalog(catalog)
    expect(late.selectedCode == "TR-06", "the remembered province is restored when the catalog arrives")
    defaults.set("TR-77x", forKey: ProvinceSelectionModel.lastProvinceKey)
    expect(ProvinceSelectionModel(catalog: catalog, defaults: defaults).selected == nil, "an invalid remembered code is ignored")
    first.select(nil)
    expect(first.selected == nil, "selection can be cleared")
    print("PASS selection: sync state, search-first-match, UserDefaults persistence, invalid values")
}

@MainActor
private func testAppModel(provinces: [ProvinceManifestEntry], routingDirectory: URL) async {
    let suite = "ogpx.tests.app.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { fail("cannot create a test UserDefaults suite") }
    defer { defaults.removePersistentDomain(forName: suite) }

    // Size snapping.
    expect(AppModel.snappedSize(5) == 5 && AppModel.snappedSize(0.2) == 1 && AppModel.snappedSize(99) == 30, "size is clamped to 1...30")
    expect(AppModel.snappedSize(5.26) == 5.5 && AppModel.snappedSize(5.24) == 5 && AppModel.snappedSize(12.75) == 13, "size snaps to 0.5 km")
    expect(AppModel.snappedSize(.nan) == 5 && AppModel.snappedSize(.infinity) == 5, "non-finite size falls back to the default")
    let model = AppModel(directory: routingDirectory, defaults: defaults)
    expect(model.step == .province && !model.browser.isActive, "at launch the results screen is not on screen: the browser starts inactive")
    model.sizeKm = 7.3
    expect(model.sizeKm == 7.5, "the size property snaps: \(model.sizeKm)")
    model.sizeKm = 100
    expect(model.sizeKm == 30 && model.sizing.targetKm == 30 && model.sizing.mode == .routeLength, "sizing is route length, clamped")
    model.sizeKm = 5
    expect(model.activity == .running && model.sizeKm == 5, "defaults: run, 5 km")

    // Loading.
    expect(model.loadState == .loading, "starts in the loading state")
    await model.loadData()
    expect(model.loadState == .ready && model.map?.outlines.count == provinces.count, "data loads: \(model.loadState)")
    expect(model.selection.catalog.provinces.count == provinces.count && model.dataVersion != nil, "catalog and data version are set")

    // Wizard rules.
    expect(model.step == .province && !model.canAdvance && !model.canGo(to: .draw) && !model.canGo(to: .results), "step 1 needs a province")
    model.next()
    expect(model.step == .province, "next is ignored without a province")
    model.selection.select("TR-39")
    expect(model.canAdvance && model.canGo(to: .draw) && !model.canGo(to: .results), "a province unlocks step 2 only")
    model.next()
    expect(model.step == .draw && !model.canFindRoutes && !model.canAdvance, "step 2 needs a valid drawing")
    model.findRoutes()
    expect(model.step == .draw, "find routes is ignored without a drawing")
    model.drawing.beginStroke(at: pt(0.1, 0.1))
    model.drawing.endStroke(at: pt(0.9, 0.7))
    expect(!model.canFindRoutes, "an invalid drawing cannot be searched")
    model.drawing.clear()
    model.drawing.applyTemplate(.heart)
    expect(model.canFindRoutes && !model.canGo(to: .results), "a valid drawing enables find routes, but results need a search")
    model.findRoutes()
    expect(model.step == .results && model.run.isRunning, "find routes starts the search and shows the results step")
    model.back()
    expect(model.step == .draw && model.run.state == .idle && model.drawing.template == .heart, "back cancels the running search and keeps the drawing")
    expect(!model.canGo(to: .results), "a cancelled search leaves no results")
    model.next()
    expect(model.step == .results, "next on the draw step starts the search")
    await model.run.waitForCompletion()
    expect(model.run.state == .finished && model.run.results != nil, "the search finishes: \(model.run.state)")
    expect(model.canGo(to: .results), "results exist for the unchanged request")
    model.go(to: .province)
    expect(model.step == .province && model.canGo(to: .results), "finished results stay reachable from the step indicator")
    model.go(to: .results)
    expect(model.step == .results && model.browser.results != nil, "jumping back to the results works and the browser has them")
    expect(model.browser.isActive, "the results screen is active: the map may render tiles and rasters")
    model.go(to: .draw)
    expect(!model.browser.isActive, "leaving the results screen deactivates the browser (its renders in flight are cancelled)")
    model.activity = .cycling
    expect(!model.canGo(to: .results), "changing the activity invalidates the finished results")
    model.activity = .running
    expect(model.canGo(to: .results), "restoring the request makes them valid again")
    model.findRoutes()
    expect(model.step == .results && !model.run.isRunning && model.run.state == .finished, "find routes with an unchanged request reuses the results")
    expect(model.browser.isActive, "find routes shows the results screen again: the browser is active")
    model.cancelSearch()
    expect(model.step == .draw && !model.browser.isActive, "cancelSearch returns to the drawing and deactivates the browser")

    // Failures: no data directory, damaged manifest, unsupported format.
    let broken = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-broken-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: broken) }
    let missing = AppModel(directory: broken, defaults: defaults)
    await missing.loadData()
    guard case .failed = missing.loadState, missing.map == nil else { fail("an empty data directory must fail: \(missing.loadState)") }
    try? Data("{ not json".utf8).write(to: broken.appendingPathComponent("provinces.json"))
    let corrupt = AppModel(directory: broken, defaults: defaults)
    await corrupt.loadData()
    guard case .failed = corrupt.loadState else { fail("a corrupt manifest must fail: \(corrupt.loadState)") }
    try? Data(#"{"dataVersion":"x","formatVersion":4,"provinces":[]}"#.utf8).write(to: broken.appendingPathComponent("provinces.json"))
    let old = AppModel(directory: broken, defaults: defaults)
    await old.loadData()
    guard case let .failed(problem) = old.loadState, problem.kind == .unsupportedFormat, problem.fileName == "provinces.json" else { fail("an old pack format must fail: \(old.loadState)") }
    print("PASS app model: size snapping, wizard rules, back keeps the drawing, load success and three failure kinds")
}

// MARK: - Province cache

private func testProvinceCache(routingDirectory: URL, provinces: [ProvinceManifestEntry]) async throws {
    let cache = ProvinceCache(directory: routingDirectory, capacity: 2)
    func state(_ cache: ProvinceCache) async -> (loads: Int, codes: [String]) {
        (await cache.loadCount, await cache.cachedCodes)
    }
    let first = try await cache.province(for: "TR-39")
    expect(first.entry.nameTr == "Kırklareli" && first.graph.nodeCount > 0, "loads a province")
    expect(first.matchProvince.boundarySource == .pack, "the matcher province carries the pack boundary")
    _ = try await cache.province(for: "TR-12")
    var now = await state(cache)
    expect(now.loads == 2 && now.codes == ["TR-39", "TR-12"], "two provinces cached: \(now)")
    _ = try await cache.province(for: "TR-39")
    now = await state(cache)
    expect(now.loads == 2 && now.codes == ["TR-12", "TR-39"], "a hit reuses the cache and refreshes the order: \(now)")
    _ = try await cache.province(for: "TR-77")
    now = await state(cache)
    expect(now.codes == ["TR-39", "TR-77"], "least recently used province is evicted (capacity 2): \(now)")
    _ = try await cache.province(for: "TR-12")
    now = await state(cache)
    expect(now.loads == 4, "an evicted province is loaded again: \(now)")
    do {
        _ = try await cache.province(for: "TR-99")
        fail("unknown province should throw")
    } catch {}
    now = await state(cache)
    expect(now.codes.count == 2, "a failed load does not change the cache: \(now)")

    // Concurrent requests for one province load it once.
    let shared = ProvinceCache(directory: routingDirectory, capacity: 3)
    try await withThrowingTaskGroup(of: Int.self) { group in
        for _ in 0..<4 { group.addTask { try await shared.province(for: "TR-39").graph.nodeCount } }
        var counts = Set<Int>()
        for try await count in group { counts.insert(count) }
        expect(counts.count == 1, "all callers get the same province")
    }
    now = await state(shared)
    expect(now.loads == 1, "concurrent requests load once, got \(now.loads)")

    // A damaged pack is reported, never cached.
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-cache-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard let entry = provinces.first(where: { $0.code == "TR-39" }) else { fail("TR-39 missing") }
    var bytes = try Data(contentsOf: routingDirectory.appendingPathComponent(entry.file))
    bytes[bytes.count / 2] ^= 0xFF
    try bytes.write(to: temporary.appendingPathComponent(entry.file))
    try Data(contentsOf: routingDirectory.appendingPathComponent("provinces.json")).write(to: temporary.appendingPathComponent("provinces.json"))
    let damaged = ProvinceCache(directory: temporary)
    do {
        _ = try await damaged.province(for: "TR-39")
        fail("a damaged pack must not load")
    } catch {}
    now = await state(damaged)
    expect(now.codes.isEmpty, "a damaged pack is not cached")
    print("PASS province cache: load, LRU eviction at capacity, concurrent single load, damaged pack, unknown code")
}

// MARK: - Messages and the String Catalog

private struct CatalogEntry {
    let tr: String
    let en: String
}

@MainActor
private func testMessagesAndLocalization(routingDirectory: URL) {
    let appDirectory = routingDirectory.deletingLastPathComponent().deletingLastPathComponent()
    let catalogURL = appDirectory.appendingPathComponent("Resources/Localizable.xcstrings")
    guard let data = try? Data(contentsOf: catalogURL),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let strings = root["strings"] as? [String: [String: Any]] else {
        fail("cannot read the String Catalog at \(catalogURL.path)")
    }
    var catalog: [String: CatalogEntry] = [:]
    for (key, value) in strings {
        let localizations = value["localizations"] as? [String: [String: Any]] ?? [:]
        func text(_ language: String) -> String? {
            guard let unit = localizations[language]?["stringUnit"] as? [String: Any],
                  unit["state"] as? String == "translated" else { return nil }
            return unit["value"] as? String
        }
        guard let tr = text("tr"), !tr.isEmpty, let en = text("en"), !en.isEmpty else {
            fail("String Catalog key '\(key)' lacks a translated Turkish or English value")
        }
        catalog[key] = CatalogEntry(tr: tr, en: en)
        func placeholders(_ text: String) -> Set<String> {
            Set((0..<4).map { "{\($0)}" }.filter { text.contains($0) })
        }
        expect(placeholders(tr) == placeholders(en), "placeholders differ between Turkish and English for '\(key)'")
    }

    // Every matcher status maps to localized text (ShapeMatchStatus.summary is English developer text, never shown).
    // The samples live next to the switch in UIMessages; every case maps to existing, translated keys.
    let statuses = UIMessages.sampleStatuses
    for status in statuses {
        let message = UIMessages.message(for: status)
        for key in message.keys {
            guard let entry = catalog[key] else { fail("status \(status) maps to '\(key)', which is not in the String Catalog") }
            expect(!entry.tr.isEmpty && !entry.en.isEmpty, "status \(status) needs both languages")
        }
        if case let .invalidPack(reason) = status {
            expect(!catalog[message.key]!.en.contains(reason) && !(message.detailKey.flatMap { catalog[$0]?.en }?.contains(reason) ?? false),
                   "the technical reason stays out of the UI text")
        }
    }
    expect(Set(statuses.map { UIMessages.message(for: $0).key }).count >= 6, "statuses use distinct message keys")

    // The text (Write mode) wording of the no-route statuses exists in both languages, fills its placeholders, names the word or
    // letters and never tells the user to simplify a drawing; the suggestion list and the ranking note exist too.
    var textKeys: [String] = []
    for status in statuses {
        let message = UIMessages.message(for: status, isText: true)
        if case .noSuitableRoute = status {
            expect(message.key == UIMessages.message(for: status).key + ".text", "text wording for \(status)")
            guard let entry = catalog[message.key] else { fail("text status \(status) maps to '\(message.key)', which is not in the String Catalog") }
            for text in [entry.tr.lowercased(), entry.en.lowercased()] {
                expect(!text.contains("simplify") && !text.contains("sadeleştir") && !text.contains("drawing") && !text.contains("çizim"),
                       "the text wording for \(status) must not talk about the drawing: \(text)")
                expect(text.contains("word") || text.contains("letters") || text.contains("kelime") || text.contains("harf"),
                       "the text wording for \(status) names the word or its letters")
            }
            textKeys.append(message.key)
        } else {
            expect(message == UIMessages.message(for: status), "only the no-route messages differ for text (\(status))")
        }
    }
    expect(Set(textKeys).count == 4, "four distinct text no-route messages")
    for key in ["results.text.rankingNote", "results.drawing.rankingNote", "results.suggestion.text.size", "results.suggestion.text.shorter"] {
        expect(catalog[key] != nil, "'\(key)' is in the String Catalog")
    }
    expect(catalog["results.text.rankingNote"]?.tr == "Sıralama harflerin okunabilirliğini de hesaba katar."
           && catalog["results.text.rankingNote"]?.en == "The order also takes letter readability into account.", "the ranking note wording")
    expect(catalog["results.drawing.rankingNote"]?.tr == "Sıralama rota uzunluğunu da hesaba katar."
           && catalog["results.drawing.rankingNote"]?.en == "The order also takes the route length into account.", "the drawing ranking note wording")

    // Every normalizer error maps to localized text, too.
    let errors = UIMessages.sampleShapeErrors
    for error in errors {
        let message = UIMessages.message(for: error)
        expect(catalog[message.key] != nil, "error \(error) maps to '\(message.key)', which is not in the String Catalog")
        expect(!(catalog[message.key]?.en.contains(error.description) ?? false), "UI text must not reuse ShapeError.description")
    }

    // Every text mode error maps to localized text, too.
    let textErrors = UIMessages.sampleTextErrors
    for error in textErrors {
        let message = UIMessages.message(for: error)
        guard let entry = catalog[message.key] else { fail("text error \(error) maps to '\(message.key)', which is not in the String Catalog") }
        for template in [entry.tr, entry.en] {
            let text = L10n.substitute(template, arguments: message.arguments, locale: Locale(identifier: "tr_TR"))
            expect(!text.contains("{") && !text.contains(error.description), "text error \(error): every placeholder filled, no developer text (\(text))")
        }
    }
    expect(L10n.substitute("{0} {1}", arguments: [.percent(0.123), .text("Ö, G")], locale: Locale(identifier: "tr_TR")) == "%12 Ö, G",
           "percentages and plain text arguments")

    // Keys that are built from enums (quality bands, phases, undo action names, durations) exist in the catalog.
    let enumKeys = QualityBand.allCases.map(\.catalogKey) + MatchRunPhase.allCases.map(\.catalogKey)
        + DrawingAction.allCases.map(\.catalogKey) + DataProblem.Kind.allCases.map(\.catalogKey) + SaveFailureReason.allCases.map(\.catalogKey)
        + InputMode.allCases.map(\.catalogKey)
        + ["duration.minutes", "duration.hoursMinutes", "quality.score"]
    for key in enumKeys { expect(catalog[key] != nil, "enum-derived key '\(key)' is missing from the String Catalog") }
    expect(catalog["quality.veryGood"]?.tr == "Çok iyi uyum" && catalog["quality.good"]?.tr == "İyi uyum" && catalog["quality.rough"]?.tr == "Kaba uyum", "Turkish band names as specified")

    // Placeholders and number formatting follow the locale.
    let tr = Locale(identifier: "tr_TR"), en = Locale(identifier: "en_US")
    expect(L10n.substitute(catalog["status.found.many"]!.tr, arguments: [.count(3)], locale: tr) == "3 rota bulundu", "TR count text")
    expect(L10n.substitute(catalog["status.found.many"]!.en, arguments: [.count(4)], locale: en) == "Found 4 routes", "EN count text")
    let large = L10n.substitute(catalog["status.tooLarge"]!.en, arguments: [.kilometers(12.34), .kilometers(8)], locale: en)
    expect(large.contains("12.3") && large.contains("8.0") && !large.contains("{"), "EN kilometres: \(large)")
    let largeTr = L10n.substitute(catalog["status.tooLarge"]!.tr, arguments: [.kilometers(12.34), .kilometers(8)], locale: tr)
    expect(largeTr.contains("12,3") && largeTr.contains("8,0"), "TR kilometres use the decimal comma: \(largeTr)")
    expect(SizeFormatting.kilometers(5, locale: tr) == "5,0 km" && SizeFormatting.kilometers(12.5, locale: en) == "12.5 km", "size formatting follows the locale")

    // Every catalog key used by the app's sources exists; keys are namespaced "area.name".
    let prefixes = Set(catalog.keys.compactMap { $0.split(separator: ".").first.map(String.init) })
    guard let regex = try? NSRegularExpression(pattern: "\"([a-z][A-Za-z0-9]*(?:\\.[A-Za-z0-9]+)+)\"") else { fail("bad regex") }
    var used = Set<String>()
    var scanned = 0
    for folder in ["Features", "State", "DesignSystem"] {
        guard let files = FileManager.default.enumerator(at: appDirectory.appendingPathComponent(folder), includingPropertiesForKeys: nil) else { continue }
        for case let file as URL in files where file.pathExtension == "swift" {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            scanned += 1
            if folder != "DesignSystem" {
                // The developer text ShapeMatchStatus.summary must never reach the UI or the state layer.
                for line in source.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    expect(!line.contains(".summary"), "\(file.lastPathComponent) uses .summary (developer-only text): \(line)")
                }
            }
            for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                guard let range = Range(match.range(at: 1), in: source) else { continue }
                let literal = String(source[range])
                if let prefix = literal.split(separator: ".").first, prefixes.contains(String(prefix)) { used.insert(literal) }
            }
        }
    }
    let missing = used.filter { catalog[$0] == nil }.sorted()
    expect(missing.isEmpty, "keys used in the sources but missing from the String Catalog: \(missing)")
    expect(scanned >= 10 && used.count >= 30, "the key scan found too little (\(scanned) files, \(used.count) keys)")

    // And the other way round: no unused keys. A key is used when it appears as a literal in an app source (the debug harness
    // does not count) or is built from an enum.
    var sources = ""
    if let files = FileManager.default.enumerator(at: appDirectory, includingPropertiesForKeys: nil) {
        for case let file as URL in files where file.pathExtension == "swift" && !file.path.contains("/Features/Debug/") {
            sources += (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
    }
    let derived = Set(MatchRunPhase.allCases.map(\.catalogKey) + DataProblem.Kind.allCases.map(\.catalogKey)
        + SaveFailureReason.allCases.map(\.catalogKey))
    let unused = catalog.keys.filter { !derived.contains($0) && !sources.contains("\"\($0)\"") }.sorted()
    expect(unused.isEmpty, "String Catalog keys no source uses: \(unused)")
    print("PASS localization: \(catalog.count) catalog keys complete in tr+en, all \(statuses.count) statuses and \(errors.count) shape errors mapped, \(used.count) keys used in \(scanned) sources exist, locale formatting")
}

// MARK: - Results, quality bands, durations

@MainActor
private func testQualityAndDurations() {
    expect(QualityBand(score: 100) == .veryGood && QualityBand(score: 70) == .veryGood, ">= 70 is very good")
    expect(QualityBand(score: 69.99) == .good && QualityBand(score: 55) == .good, "55..<70 is good")
    expect(QualityBand(score: 54.99) == .rough && QualityBand(score: 35) == .rough, "35..<55 is rough")
    expect(QualityBand(score: 34.99) == nil && QualityBand(score: 0) == nil, "below 35 has no band")

    let pace = ActivityPace()
    expect(near(pace.seconds(for: .running, lengthMeters: 10_000), 3_600, 1e-6), "run 10 km at 6:00/km is 1 h")
    expect(near(pace.seconds(for: .walking, lengthMeters: 5_000), 3_600, 1e-6), "walk 5 km at 12:00/km is 1 h")
    expect(near(pace.seconds(for: .cycling, lengthMeters: 30_000), 5_400, 1e-6), "ride 30 km at 20 km/h is 1.5 h")
    var slow = ActivityPace()
    slow.cyclingKilometersPerHour = 0
    expect(slow.seconds(for: .cycling, lengthMeters: 1_000) == 0, "a zero speed does not divide by zero")

    expect(DurationFormatting.message(seconds: 20) == UIMessage("duration.minutes", arguments: [.count(1)]), "durations are at least a minute")
    expect(DurationFormatting.message(seconds: 52 * 60 + 20) == UIMessage("duration.minutes", arguments: [.count(52)]), "52 minutes")
    expect(DurationFormatting.message(seconds: 3_600 + 12 * 60) == UIMessage("duration.hoursMinutes", arguments: [.count(1), .count(12)]), "1 h 12 min")
    expect(DurationFormatting.message(seconds: 59.6 * 60) == UIMessage("duration.hoursMinutes", arguments: [.count(1), .count(0)]), "59.6 minutes rounds to 1 h 0 min")
    print("PASS quality bands (boundaries 70/55/35) and duration estimates (run 6:00/km, walk 12:00/km, ride 20 km/h)")
}

// MARK: - Map camera, polyline metrics, previews

@MainActor
private func testMapCameraAndMetrics() {
    let size = CGSize(width: 800, height: 600)
    var camera = MapCamera(center: CGPoint(x: 1_000, y: -500), scale: 0.05)
    let probe = CGPoint(x: 1_240, y: -310)
    let there = camera.viewPoint(probe, in: size)
    let back = camera.mapPoint(there, in: size)
    expect(near(Double(back.x), 1_240, 1e-6) && near(Double(back.y), -310, 1e-6), "camera view <-> map round trip")
    expect(camera.viewPoint(camera.center, in: size) == CGPoint(x: 400, y: 300), "the centre maps to the view centre")
    let visible = camera.visibleBounds(in: size)
    expect(near(Double(visible.width), 800 / 0.05, 1e-6) && near(Double(visible.midX), 1_000, 1e-6), "visible bounds")

    // Pan: content follows the pointer, so the centre moves the other way.
    let panned = { () -> MapCamera in var c = camera; c.pan(byView: CGSize(width: 100, height: -50)); return c }()
    expect(near(Double(panned.center.x), 1_000 - 100 / 0.05, 1e-6) && near(Double(panned.center.y), -500 + 50 / 0.05, 1e-6), "pan moves the centre against the drag")

    // Zoom keeps the map point under the anchor in place.
    let anchor = CGPoint(x: 600, y: 200)
    let anchorMap = camera.mapPoint(anchor, in: size)
    camera.zoom(by: 2, around: anchor, in: size)
    let anchorAfter = camera.mapPoint(anchor, in: size)
    expect(near(Double(camera.scale), 0.1, 1e-9) && near(Double(anchorAfter.x), Double(anchorMap.x), 1e-6) && near(Double(anchorAfter.y), Double(anchorMap.y), 1e-6),
           "zoom around an anchor keeps the point under it fixed")
    camera.zoom(by: 1e9, around: anchor, in: size)
    expect(camera.scale == MapCamera.maximumScale, "zoom is clamped at the maximum scale")
    camera.zoom(by: 1e-12, around: anchor, in: size)
    expect(camera.scale == MapCamera.minimumScale, "zoom is clamped at the minimum scale")
    let unchanged = camera
    camera.zoom(by: .nan, around: anchor, in: size)
    camera.zoom(by: -2, around: anchor, in: size)
    expect(camera == unchanged, "invalid zoom factors are ignored")

    let fit = MapCamera.fitting(CGRect(x: 0, y: 0, width: 4_000, height: 1_000), in: size, padding: 50)
    expect(near(Double(fit.scale), 700.0 / 4_000, 1e-9) && fit.center == CGPoint(x: 2_000, y: 500), "fitting uses the tighter axis with padding")
    let dot = MapCamera.fitting(CGRect(x: 10, y: 10, width: 0, height: 0), in: size, padding: 50)
    expect(dot.center == CGPoint(x: 10, y: 10) && dot.scale.isFinite, "fitting a single point is finite")

    // Polyline metrics and arrows.
    let line = PolylineMetrics(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)])
    expect(near(line.totalLength, 200, 1e-9) && line.cumulative == [0, 100, 200], "cumulative lengths")
    let mid = line.sample(at: 50)
    expect(mid?.point == CGPoint(x: 50, y: 0) && near(mid?.heading ?? 9, 0, 1e-9), "sample on the first segment heads east")
    let turn = line.sample(at: 150)
    expect(turn?.point == CGPoint(x: 100, y: 50) && near(turn?.heading ?? 9, Double.pi / 2, 1e-9), "sample on the second segment heads south (y down)")
    expect(line.sample(at: -5)?.point == CGPoint(x: 0, y: 0) && line.sample(at: 999)?.point == CGPoint(x: 100, y: 100), "samples are clamped to the line")
    expect(line.arrowDistances(spacing: 80) == [40, 120], "arrows every spacing, half a spacing in")
    expect(line.arrowDistances(spacing: 1_000).isEmpty && line.arrowDistances(spacing: 0).isEmpty, "no arrows on a line shorter than half a spacing")
    expect(PolylineMetrics(points: []).sample(at: 1) == nil && PolylineMetrics(points: [CGPoint.zero]).totalLength == 0, "degenerate lines")

    // Route preview: decimated, bounds contain both curves.
    let route = (0..<2_000).map { GeoPoint(latitude: 41 + Double($0) * 1e-5, longitude: 28 + sin(Double($0) / 100) * 1e-3) }
    let shape = (0..<100).map { GeoPoint(latitude: 41 + Double($0) * 2e-4, longitude: 28.0005) }
    let preview = RoutePreview(route: route, shape: shape, maxPoints: 300)
    expect(preview.route.count == 300 && preview.shape.count == 100, "the route is decimated to the point budget")
    expect(preview.route.first == CGPoint(x: 0, y: 0), "the plane is centred on the route's first point")
    expect((preview.route + preview.shape).allSatisfy { preview.bounds.insetBy(dx: -1e-6, dy: -1e-6).contains($0) }, "the preview bounds contain both curves")
    print("PASS map camera (round trip, pan, anchored zoom, clamps, fit), polyline metrics and arrows, route preview")
}

// MARK: - The matching run

@MainActor
private func testMatchRun(routingDirectory: URL, quick: Bool) async throws {
    let entryDrawing = DrawingModel()
    entryDrawing.applyTemplate(.heart)
    guard let shape = entryDrawing.normalizedShape else { fail("heart template must be valid") }
    func request(_ code: String, name: String, activity: RoutingActivity = .running, km: Double = 5) throws -> MatchRequest {
        MatchRequest(provinceCode: code, provinceName: name, shape: shape, activity: activity,
                     sizing: try ShapeSizing(mode: .routeLength, targetKm: km), strokes: entryDrawing.strokes)
    }
    let cache = ProvinceCache(directory: routingDirectory)
    let run = MatchRunModel(cache: cache)
    expect(run.state == .idle && run.results == nil && !run.isRunning, "a new run model is idle")

    // A real search on Kırklareli: states, progress, results.
    let kirklareli = try request("TR-39", name: "Kırklareli")
    var sawLoading = false
    run.start(kirklareli)
    var fractions: [Double] = []
    while run.isRunning {
        switch run.state {
        case .loadingPack: sawLoading = true
        case let .matching(_, fraction): fractions.append(fraction)
        default: break
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    await run.waitForCompletion()
    expect(run.state == .finished, "the run finishes: \(run.state)")
    expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 } && fractions.allSatisfy { $0 >= 0 && $0 <= 1 }, "progress is monotonic within 0...1")
    expect(sawLoading || !fractions.isEmpty, "the pack loading / matching states were observed")
    guard let results = run.results else { fail("a finished run has results") }
    expect(results.request == kirklareli && run.hasResults(for: kirklareli), "results belong to the request")
    let otherSize = try request("TR-39", name: "Kırklareli", km: 6)
    expect(!run.hasResults(for: otherSize), "a different size is a different request")
    expect(!results.items.isEmpty && results.items.count <= 5, "up to five results (\(results.items.count))")
    expect(results.items.map(\.rank) == Array(1...results.items.count), "results are in the matcher's order (ranks 1, 2, ...)")
    for item in results.items {
        expect(item.band == QualityBand(score: item.score) && item.band != nil, "band matches the score (\(item.score))")
        expect(item.lengthMeters > 500 && item.route.count > 10 && item.placedShape.count > 10, "route and placed shape are present")
        expect(near(item.duration(for: .running, pace: ActivityPace()), item.lengthMeters / 1_000 * 360, 1e-6), "running duration at 6:00/km")
        expect(item.preview.route.count <= 400 && !item.preview.bounds.isNull, "the card preview is bounded")
        // The route as drawn and exported is the display geometry of the matcher's route; the matcher's own polyline and length
        // stay available, and the edges link the two.
        expect(!item.routeEdges.isEmpty && item.route.first == item.matchedRoute.first && item.route.last == item.matchedRoute.last,
               "the display route starts and ends where the matcher's route does")
        expect(item.route.count > item.matchedRoute.count, "the display route has more vertices than the 25 m routing polyline (\(item.route.count) against \(item.matchedRoute.count))")
        expect(near(item.lengthMeters, RouteResultItem.length(of: item.route), 1e-9) && item.lengthMeters >= item.routingLengthMeters * 0.999 && item.lengthMeters <= item.routingLengthMeters * 1.06,
               "the displayed length is measured along the display route (\(item.lengthMeters) m against \(item.routingLengthMeters) m of routing geometry)")
    }
    expect(results.statusMessage.key == (results.items.count == 1 ? "status.found.one" : "status.found.many"), "status message for \(results.items.count) routes")
    expect(!results.showsSparseBicycleWarning && !results.showsSuggestions && results.packProblem == nil, "a foot search with results shows no warnings")

    // Cancel: back to idle, no results, and nothing arrives afterwards.
    run.start(try request("TR-39", name: "Kırklareli", km: 4))
    run.cancel()
    await run.waitForCompletion()
    expect(run.state == .idle && run.results == nil && run.request == nil, "cancel resets the run")
    try await Task.sleep(for: .milliseconds(1_200))
    expect(run.state == .idle && run.results == nil, "no late result after cancel")

    // A newer start supersedes an older one: only the second request's results appear.
    run.start(try request("TR-12", name: "Bingöl", km: 3))
    let second = try request("TR-39", name: "Kırklareli", km: 3)
    run.start(second)
    await run.waitForCompletion()
    while run.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    expect(run.state == .finished && run.results?.request == second, "the latest start wins")

    // A search that widens (a Bingöl circle the lattice cannot place): the screen shows the widening phase, the bar starts
    // again and stays below 100 %, and Cancel works during the retry (full suite only).
    let circle = MatchRequest(provinceCode: "TR-12", provinceName: "Bingöl", shape: try ShapeTemplate.circle.normalizedShape(),
                              activity: .running, sizing: try ShapeSizing(mode: .routeLength, targetKm: 5), strokes: [])
    for cancelling in quick ? [] : [false, true] {
        run.start(circle)
        var narrow: [Double] = [], wide: [Double] = []
        var cancelled = false
        while run.isRunning {
            if case let .matching(phase, fraction) = run.state {
                if phase == .widening {
                    wide.append(fraction)
                    if cancelling { run.cancel(); cancelled = true }
                } else {
                    expect(wide.isEmpty, "no earlier phase after the search widened")
                    narrow.append(fraction)
                }
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        await run.waitForCompletion()
        expect(!wide.isEmpty && wide.allSatisfy { $0 < 1 } && narrow.allSatisfy { $0 < 1 }, "the widening phase is shown, never at 100 %")
        expect(zip(wide, wide.dropFirst()).allSatisfy { $0 <= $1 }, "progress is monotonic while widening")
        if cancelling {
            expect(cancelled && run.state == .idle && run.results == nil, "Cancel during a retry resets the run")
        } else {
            expect(run.state == .finished && run.results?.items.isEmpty == false && run.results?.diagnostics.retries == 1,
                   "the retry finds routes")
        }
    }

    // A damaged pack makes the run fail with a diagnostic (the UI shows the data-pack error screen).
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-run-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let manifestURL = routingDirectory.appendingPathComponent("provinces.json")
    try Data(contentsOf: manifestURL).write(to: temporary.appendingPathComponent("provinces.json"))
    let packName = "tr-39-kirklareli.ogpx"
    var bytes = try Data(contentsOf: routingDirectory.appendingPathComponent(packName))
    bytes[bytes.count / 3] ^= 0xFF
    try bytes.write(to: temporary.appendingPathComponent(packName))
    let broken = MatchRunModel(cache: ProvinceCache(directory: temporary))
    broken.start(kirklareli)
    await broken.waitForCompletion()
    guard case .failed = broken.state, broken.results == nil else { fail("a damaged pack must fail the run: \(broken.state)") }
    broken.cancel()
    expect(broken.state == .idle, "leaving a failed run resets it")

    // Honest statuses from outcomes without routes.
    let empty = ShapeMatchDiagnostics()
    func outcome(_ status: ShapeMatchStatus) -> ShapeMatchOutcome { ShapeMatchOutcome(status: status, routes: [], diagnostics: empty) }
    let bike = try request("TR-12", name: "Bingöl", activity: .cycling)
    let none = MatchResults(request: bike, outcome: outcome(.noSuitableRoute(.belowMinimumScore(best: 20))), elapsedSeconds: 1)
    expect(none.items.isEmpty && none.showsSuggestions && none.showsSparseBicycleWarning, "no route on a bicycle search: suggestions and the sparse-network warning")
    let foot = MatchResults(request: try request("TR-12", name: "Bingöl"), outcome: outcome(.noSuitableRoute(.noAlignedCandidates)), elapsedSeconds: 1)
    expect(foot.showsSuggestions && !foot.showsSparseBicycleWarning, "no route on foot: suggestions, no bicycle warning")
    let large = MatchResults(request: bike, outcome: outcome(.shapeTooLarge(requiredMeters: 12_000, availableMeters: 8_000)), elapsedSeconds: 1)
    expect(!large.showsSuggestions && !large.showsSparseBicycleWarning && large.statusMessage.key == "status.tooLarge", "too large: its own message")
    expect(large.statusMessage.arguments == [.kilometers(12), .kilometers(8)], "too large shows the numbers in km")
    let invalid = MatchResults(request: bike, outcome: outcome(.invalidPack(reason: "boundary section: broken")), elapsedSeconds: 1,
                               packFileName: "tr-12-bingol.ogpx")
    expect(invalid.packProblem == DataProblem(kind: .damaged, fileName: "tr-12-bingol.ogpx", developerDetail: "boundary section: broken")
           && !invalid.showsSparseBicycleWarning, "invalidPack is a damaged pack; the reason stays developer text")
    // A bicycle search that found nothing at all warns as well.
    expect(MatchResults(request: bike, outcome: outcome(.found(count: 0)), elapsedSeconds: 0).showsSparseBicycleWarning,
           "a bicycle search without any result warns")
    print("PASS match run: progress, results with bands/durations, cancel (no late result)\(quick ? "" : ", widening phase and cancel during a retry"), superseding start, damaged pack, honest statuses and warnings")
}

// MARK: - Road index and map LOD

/// A small deterministic generator (SplitMix64) so randomised tests reproduce.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// Whether the bounding box of feature `id` (the display line of an edge, or a display-layer polyline) touches `rect`.
private func featureBoxIntersects(_ index: RoadMapIndex, feature: Int, rect: CGRect) -> Bool {
    let points = index.plane.points(index.geometry(ofFeature: feature))
    return MapPlane.bounds(of: points).intersects(rect)
}

@MainActor
private func testRoadMapIndex(store: BundledProvincePackStore, quick: Bool) throws {
    let graph = try store.loadGraph(for: "TR-12")
    let plane = MapPlane(origin: graph.bounds.center)
    let clock = DispatchTime.now().uptimeNanoseconds
    let index = RoadMapIndex(graph: graph, plane: plane)
    let buildMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - clock) / 1e6

    expect(RoadMapIndex.shownTiers(metersPerPixel: 200) == [.major, .secondary] && RoadMapIndex.shownTiers(metersPerPixel: 20) == [.major, .secondary]
           && RoadMapIndex.shownTiers(metersPerPixel: 10) == [.major, .secondary, .minor] && RoadMapIndex.shownTiers(metersPerPixel: 2) == RoadTier.allCases,
           "level of detail of the tile placeholder: more road classes as the map zooms in")
    expect(RoadMapIndex.fillTarget(metersPerPixel: 400) == 2 && RoadMapIndex.fillTarget(metersPerPixel: 100) == 6
           && RoadMapIndex.fillTarget(metersPerPixel: 25) == 90 && RoadMapIndex.fillTarget(metersPerPixel: 3) > 5_000, "coverage fill target per fine cell")
    expect(RoadTier(.motorway) == .major && RoadTier(.tertiary) == .secondary && RoadTier(.residential) == .minor && RoadTier(.footway) == .path && RoadTier(.unknown) == .path, "road classes map to tiers")
    expect(RoadMapIndex.simplificationTolerance(metersPerPixel: 3) == 0 && RoadMapIndex.simplificationTolerance(metersPerPixel: 8) == 4
           && RoadMapIndex.simplificationTolerance(metersPerPixel: 400) == 128, "simplification tolerance is a power of two from 6 m/px up")

    // The vector range (below 5 m/px): every tier, the full geometry, no thinning, no fill, whatever the view.
    let vectorBounds = MapPlane.bounds(of: [GeoPoint(latitude: graph.bounds.minLatitude, longitude: graph.bounds.minLongitude),
                                            GeoPoint(latitude: graph.bounds.maxLatitude, longitude: graph.bounds.maxLongitude)].map(plane.point))
    for mpp in [1.0, 4.9] as [CGFloat] {
        let vectorPlan = index.plan(visible: vectorBounds, metersPerPixel: mpp)
        expect(vectorPlan.shownTiers == RoadTier.allCases && vectorPlan.draws.allSatisfy { $0.stride == 1 && $0.tolerance == 0 && !$0.isFill },
               "vector range at \(mpp) m/px: every tier, no stride, no simplification, no fill")
    }
    expect(index.plan(visible: vectorBounds, metersPerPixel: 100).draws.allSatisfy { !$0.isFill }, "the coverage fill is off unless a plan asks for it (the province rasters do)")
    expect(index.featureCount == graph.edgeCount + graph.displayLayerCount && graph.displayLayerCount > 0, "the index holds the edges and the display layer's polylines as features")

    // Completeness: at full detail every feature touching a view rectangle is in a drawn cell of its tier.
    let province = MapPlane.bounds(of: [GeoPoint(latitude: graph.bounds.minLatitude, longitude: graph.bounds.minLongitude),
                                        GeoPoint(latitude: graph.bounds.maxLatitude, longitude: graph.bounds.maxLongitude)].map(plane.point))
    var generator = SeededGenerator(seed: 20_261_121)   // fixed seed: a failure reproduces
    var checkedTrials = 0
    for trial in 0..<6 {
        let width = Double.random(in: 2_000...40_000, using: &generator), height = Double.random(in: 2_000...30_000, using: &generator)
        let rect = CGRect(x: Double(province.minX) + Double.random(in: 0...Double(province.width), using: &generator) - width / 2,
                          y: Double(province.minY) + Double.random(in: 0...Double(province.height), using: &generator) - height / 2,
                          width: width, height: height)
        let plan = index.plan(visible: rect, metersPerPixel: 2)   // all tiers
        expect(plan.shownTiers == RoadTier.allCases && plan.drawnEdgeCount <= plan.candidateEdgeCount, "trial \(trial): plan counts")
        var drawn = Set<Int>()
        for draw in plan.draws where draw.stride == 1 { drawn.formUnion(index.edgeIDs(cell: draw.cell, tier: draw.tier)) }
        expect(plan.draws.allSatisfy { $0.stride == 1 }, "trial \(trial): TR-12 stays within every budget, so nothing is thinned")
        var touching = 0
        for feature in 0..<index.featureCount where featureBoxIntersects(index, feature: feature, rect: rect) {
            touching += 1
            expect(drawn.contains(feature), "trial \(trial): feature \(feature) intersects the view but is in no drawn cell")
        }
        if touching > 0 { checkedTrials += 1 }
    }
    expect(checkedTrials >= 4, "the completeness check must actually see edges (\(checkedTrials) of 6 trials had some)")

    // Geometry cache: the second request returns the same set without growing the cache; sets are well formed.
    let rect = province.insetBy(dx: Double(province.width) * 0.3, dy: Double(province.height) * 0.3)
    let plan = index.plan(visible: rect, metersPerPixel: 2)
    expect(!plan.draws.isEmpty, "the middle of Bingöl has roads")
    var polylineCount = 0
    for draw in plan.draws {
        let set = index.polylines(for: draw)
        expect(set.offsets.first == 0 && Int(set.offsets.last ?? -1) == set.points.count, "offsets cover the points")
        expect(zip(set.offsets, set.offsets.dropFirst()).allSatisfy { $0 < $1 }, "every polyline has at least one point")
        polylineCount += set.polylineCount
    }
    expect(polylineCount == plan.drawnEdgeCount, "one polyline per drawn edge (\(polylineCount) vs \(plan.drawnEdgeCount))")
    let cached = index.cachedSetCount
    for draw in plan.draws { _ = index.polylines(for: draw) }
    expect(index.cachedSetCount == cached && cached == plan.draws.count, "projected geometry is cached per cell and tier")

    // Thinning: with a budget far below the edge count the plan strides by powers of two, stays within the budget (up to one
    // edge of rounding per cell), and the thinned polylines are exactly every n-th edge of the cell.
    let wide = index.plan(visible: province.insetBy(dx: -50_000, dy: -50_000), metersPerPixel: 2)
    let full = index.plan(visible: province.insetBy(dx: -50_000, dy: -50_000), metersPerPixel: 2, budget: [Int.max, Int.max, Int.max, Int.max])
    expect(wide.drawnEdgeCount == full.drawnEdgeCount && full.draws.allSatisfy { $0.stride == 1 }, "the default budgets do not thin TR-12")
    let small = [200, 200, 200, 200]
    let thinned = index.plan(visible: province.insetBy(dx: -50_000, dy: -50_000), metersPerPixel: 2, budget: small)
    expect(thinned.draws.contains { $0.stride > 1 }, "a small budget forces striding")
    for tier in RoadTier.allCases {
        let draws = thinned.draws.filter { $0.tier == tier }
        let fullInTier = full.draws.filter { $0.tier == tier }.reduce(0) { $0 + $1.edgeCount }
        guard let stride = draws.first?.stride else { continue }
        expect(draws.allSatisfy { $0.stride == stride } && stride & (stride - 1) == 0, "tier \(tier): one power-of-two stride (\(stride))")
        let drawnInTier = draws.reduce(0) { $0 + ($1.edgeCount + $1.stride - 1) / $1.stride }
        expect(drawnInTier <= small[tier.rawValue] + draws.count, "tier \(tier) stays within its budget (\(drawnInTier) of \(fullInTier) edges)")
        expect(fullInTier / stride <= small[tier.rawValue] && (stride == 1 || fullInTier / (stride / 2) > small[tier.rawValue]), "tier \(tier): the stride is the smallest that fits")
    }
    if let draw = thinned.draws.first(where: { $0.stride > 1 && $0.edgeCount > 4 }) {
        let ids = index.edgeIDs(cell: draw.cell, tier: draw.tier)
        let expected = stride(from: 0, to: ids.count, by: draw.stride).map { index.geometry(ofFeature: ids[$0]).count }
        let set = index.polylines(for: RoadCellDraw(cell: draw.cell, tier: draw.tier, stride: draw.stride, edgeCount: draw.edgeCount, tolerance: 0))
        let counts = (0..<set.polylineCount).map { Int(set.offsets[$0 + 1] - set.offsets[$0]) }
        expect(counts == expected, "thinned polylines are every \(draw.stride)th edge of the cell")
    }

    // Douglas-Peucker keeps the endpoints and stays within the tolerance.
    let wiggle = (0...200).map { CGPoint(x: Double($0) * 10, y: sin(Double($0) / 7) * 6) }
    let simple = RoadMapIndex.simplified(wiggle, tolerance: 4)
    expect(simple.first == wiggle.first && simple.last == wiggle.last && simple.count < wiggle.count / 2, "simplification keeps the ends and drops vertices (\(simple.count) of \(wiggle.count))")
    func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y), px = Double(p.x - a.x), py = Double(p.y - a.y)
        let t = max(0, min(1, (px * dx + py * dy) / (dx * dx + dy * dy)))
        return ((px - t * dx) * (px - t * dx) + (py - t * dy) * (py - t * dy)).squareRoot()
    }
    let worst = wiggle.map { p in zip(simple, simple.dropFirst()).map { distance(p, $0, $1) }.min() ?? 0 }.max() ?? 0
    expect(worst <= 4 + 1e-9, "no original vertex is farther than the tolerance from the simplified line (\(worst))")
    expect(RoadMapIndex.simplified([CGPoint.zero], tolerance: 4).count == 1 && RoadMapIndex.simplified([CGPoint.zero, CGPoint(x: 1, y: 1)], tolerance: 4).count == 2, "short lines are unchanged")
    // Far-zoom raster: levels, coverage and content.
    expect(RoadFarRaster.level(forMetersPerPixel: 99) == nil && RoadFarRaster.level(forMetersPerPixel: 100) == 100
           && RoadFarRaster.level(forMetersPerPixel: 199) == 100 && RoadFarRaster.level(forMetersPerPixel: 200) == 200
           && RoadFarRaster.level(forMetersPerPixel: 399) == 200 && RoadFarRaster.level(forMetersPerPixel: 5_000) == 400, "raster level selection")
    guard let raster = RoadFarRaster.render(index: index, bounds: province, metersPerPixel: 100) else { fail("TR-12 raster must render") }
    expect(raster.bounds.contains(province) && raster.metersPerPixel == 100, "the raster covers the province")
    expect(raster.image.width == Int((Double(province.width) / 100).rounded(.up)) && raster.image.height == Int((Double(province.height) / 100).rounded(.up)), "raster size is province size / level")
    guard let data = raster.image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { fail("raster pixels") }
    var covered = 0
    let rowBytes = raster.image.bytesPerRow
    for y in 0..<raster.image.height { for x in 0..<raster.image.width where bytes[y * rowBytes + x] > 0 { covered += 1 } }
    expect(raster.image.bitsPerPixel == 8 && raster.image.bitsPerComponent == 8 && raster.image.isMask, "the raster is an 8-bit alpha mask, not RGBA")
    let fraction = Double(covered) / Double(raster.image.width * raster.image.height)
    expect(covered > 50 && fraction < 0.5, "the raster holds the roads, not a filled area (\(covered) px, \(String(format: "%.1f", fraction * 100)) %)")
    // Orientation and placement: the midpoints of many major edges lie on (or next to) raster pixels, and the same points mirrored top
    // to bottom (a flipped raster) mostly do not. North is the first bitmap row.
    let majorDraws = index.plan(visible: province, metersPerPixel: 100).draws.filter { $0.tier == .major && !$0.isFill }
    var onRaster = 0, mirrored = 0, probes = 0
    func isCovered(_ x: Int, _ y: Int) -> Bool {
        for dy in -1...1 { for dx in -1...1 {
            let cx = x + dx, cy = y + dy
            if cx >= 0, cy >= 0, cx < raster.image.width, cy < raster.image.height, bytes[cy * rowBytes + cx] > 0 { return true }
        } }
        return false
    }
    for draw in majorDraws {
        let set = index.polylines(for: draw)
        for polyline in 0..<set.polylineCount where probes < 400 {
            let start = Int(set.offsets[polyline]), end = Int(set.offsets[polyline + 1])
            guard end - start >= 2 else { continue }
            let a = set.points[start], b = set.points[start + 1]
            let px = Int(((Double(a.x) + Double(b.x)) / 2 - Double(raster.bounds.minX)) / 100)
            let py = Int(((Double(a.y) + Double(b.y)) / 2 - Double(raster.bounds.minY)) / 100)
            probes += 1
            if isCovered(px, py) { onRaster += 1 }
            if isCovered(px, raster.image.height - 1 - py) { mirrored += 1 }
        }
    }
    expect(probes >= 100, "enough major edges to probe the raster (\(probes))")
    expect(Double(onRaster) >= 0.97 * Double(probes), "major edge midpoints are on the raster: \(onRaster) of \(probes)")
    expect(Double(mirrored) <= 0.6 * Double(onRaster), "a vertically flipped raster would also match (mirrored \(mirrored) vs \(onRaster))")
    print(String(format: "PASS road map index (TR-12: %d edges + %d layer polylines, build %.1f ms): vector range unthinned, LOD tiers of the placeholder, completeness vs brute force (seeded), cached projected geometry, forced stride thinning (powers of two, budget, every n-th feature), simplification, far-zoom raster", graph.edgeCount, graph.displayLayerCount, buildMilliseconds))

    if !quick, let istanbul = try? store.loadGraph(for: "TR-34") {
        let start = DispatchTime.now().uptimeNanoseconds
        let big = RoadMapIndex(graph: istanbul, plane: MapPlane(origin: istanbul.bounds.center))
        let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        let wholeProvince = MapPlane.bounds(of: [GeoPoint(latitude: istanbul.bounds.minLatitude, longitude: istanbul.bounds.minLongitude),
                                                 GeoPoint(latitude: istanbul.bounds.maxLatitude, longitude: istanbul.bounds.maxLongitude)].map(big.plane.point))
        var lines: [String] = []
        for mpp in [400.0, 100.0, 25.0, 6.0, 1.5] {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let plan = big.plan(visible: wholeProvince, metersPerPixel: mpp)
            let planMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
            let t1 = DispatchTime.now().uptimeNanoseconds
            var points = 0
            for draw in plan.draws { points += big.polylines(for: draw).points.count }
            let geometryMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1e6
            lines.append(String(format: "%.0f m/px: plan %.1f ms, %d edges drawn of %d, first projection %.0f ms (%d points)", mpp, planMs, plan.drawnEdgeCount, plan.candidateEdgeCount, geometryMs, points))
            // Thinning applies to the shown tiers (the coverage fill is separate and bounded by the view area, checked below).
            let shown = plan.draws.filter { !$0.isFill }
            var perTier = 0
            for tier in RoadMapIndex.shownTiers(metersPerPixel: CGFloat(mpp)) {
                perTier = max(perTier, shown.filter { $0.tier == tier }.reduce(0) { $0 + ($1.edgeCount + $1.stride - 1) / $1.stride })
            }
            let limit = mpp < RoadTiles.minimumMetersPerPixel ? RoadMapIndex.vectorSafetyBudget : (RoadMapIndex.edgeBudget.max() ?? 0)
            expect(perTier <= limit + shown.count, "Istanbul at \(mpp) m/px: no shown tier exceeds its budget (\(perTier))")
            if mpp >= 25 { expect(shown.contains { $0.stride > 1 }, "Istanbul at \(mpp) m/px: the shown tiers are thinned (stride > 1)") }
            // A real view (773x418 px): the fill stays within view area / fillPixelsPerEdge (plus one edge per cell of rounding).
            let viewPlan = big.plan(visible: MapCamera(center: CGPoint(x: wholeProvince.midX, y: wholeProvince.midY), scale: CGFloat(1 / mpp)).visibleBounds(in: CGSize(width: 773, height: 418)),
                                    metersPerPixel: CGFloat(mpp), fill: true)
            let fillCells = viewPlan.draws.filter(\.isFill)
            let fillEdges = fillCells.reduce(0) { $0 + ($1.edgeCount + $1.stride - 1) / $1.stride }
            expect(Double(fillEdges) <= 773 * 418 / RoadMapIndex.fillPixelsPerEdge * 1.5 + Double(fillCells.count), "Istanbul at \(mpp) m/px: the fill is bounded by the view area (\(fillEdges) edges)")
        }
        // The far-zoom raster covers the province, is not empty and not mostly filled.
        if let raster = RoadFarRaster.render(index: big, bounds: wholeProvince, metersPerPixel: 200) {
            print(String(format: "INFO far raster Istanbul 200 m/px: %dx%d px", raster.image.width, raster.image.height))
            expect(raster.bounds.contains(CGPoint(x: wholeProvince.midX, y: wholeProvince.midY)), "the raster covers the province")
        } else { fail("the Istanbul far raster must render") }
        print(String(format: "INFO road map index on Istanbul (%d edges): build %.0f ms; whole province per zoom: %@", istanbul.edgeCount, milliseconds, lines.joined(separator: "; ")))
    }
}


// MARK: - Road style (contrast) and raster tiles

private func testMapStyle() {
    // Tier opacities fall with the tier; both appearances keep every tier readable on the land, and the lowest tiers (which are also what the
    // coverage fill draws) are at least 2:1 against it.
    let opacities = RoadTier.allCases.map(MapRoadStyle.opacity(of:))
    expect(opacities == opacities.sorted(by: >) && opacities[0] == 1 && opacities.allSatisfy { $0 > 0 && $0 <= 1 }, "tier opacities fall from major to path")
    for (name, appearance) in [("light", MapRoadStyle.light), ("dark", MapRoadStyle.dark)] {
        let ratios = RoadTier.allCases.map { MapRoadStyle.contrast(of: $0, in: appearance) }
        expect(ratios == ratios.sorted(by: >), "\(name): contrast falls from major to path (\(ratios))")
        expect(ratios[RoadTier.path.rawValue] >= 2.0 && ratios[RoadTier.minor.rawValue] >= 2.0, "\(name): path and minor tiers are at least 2:1 against the land (\(ratios))")
        expect(ratios[RoadTier.major.rawValue] >= 4.5, "\(name): major roads are at least 4.5:1 (\(ratios[0]))")
    }
    expect(MapRoadStyle.fillLineWidth(of: .path) == 1.0 && MapRoadStyle.fillLineWidth(of: .major) == 2.4, "fill/tile strokes are never thinner than one pixel")
    // The contrast maths: black on white is 21:1, identical colours 1:1.
    expect(near(MapRoadStyle.contrast(0x000000, 0xFFFFFF), 21, 1e-9) && near(MapRoadStyle.contrast(0x808080, 0x808080), 1, 1e-12), "WCAG contrast of black/white and of equal colours")
    print("INFO road contrast against the land: \(MapRoadStyle.contrastTable)")
    print("PASS map style: tier opacities, path/minor tiers at least 2:1 in light and dark mode")
}

/// The system accent colours as `NSColor.controlAccentColor` gives them in sRGB (light, dark), measured on macOS 27 with
/// `-AppleAccentColor <value>`. They are fixed here so that the test does not depend on the setting of the Mac it runs on.
private let systemAccents: [(name: String, light: UInt32, dark: UInt32)] = [
    ("blue", 0x007AFF, 0x007AFF), ("graphite", 0x989898, 0x8C8C8C), ("purple", 0x953D96, 0xA550A7), ("pink", 0xF74F9E, 0xF74F9E),
    ("red", 0xE0383E, 0xFF5257), ("orange", 0xF7821B, 0xF7821B), ("yellow", 0xFFC726, 0xFFC600), ("green", 0x62BA46, 0x62BA46),
]

/// CIE 1976 colour difference: unlike the contrast ratio it also sees hue (about 2 is just noticeable).
private func colourDifference(_ first: UInt32, _ second: UInt32) -> Double {
    func lab(_ hex: UInt32) -> [Double] {
        let rgb = [16, 8, 0].map { shift -> Double in
            let value = Double(hex >> UInt32(shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        let x = f((0.4124 * rgb[0] + 0.3576 * rgb[1] + 0.1805 * rgb[2]) / 0.95047)
        let y = f(0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2])
        let z = f((0.0193 * rgb[0] + 0.1192 * rgb[1] + 0.9505 * rgb[2]) / 1.08883)
        return [116 * y - 16, 500 * (x - y), 200 * (y - z)]
    }
    return zip(lab(first), lab(second)).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot()
}

private func testRouteOverRoads() {
    // The selected route is the accent colour between two casing strips. It must stand out from the land and from every road tier.
    for (name, light, dark) in systemAccents {
        for (look, accent, appearance, isDark) in [("light", light, MapRoadStyle.light, false), ("dark", dark, MapRoadStyle.dark, true)] {
            let route = MapRoadStyle.routeInk(accent: accent, isDark: isDark)
            let roads = RoadTier.allCases.map { MapRoadStyle.composite(appearance, opacity: MapRoadStyle.opacity(of: $0)) }
            let land = MapRoadStyle.contrast(route, appearance.land), casing = MapRoadStyle.contrast(route, appearance.casing)
            let ratios = roads.map { MapRoadStyle.contrast(route, $0) }, differences = roads.map { colourDifference(route, $0) }
            let casingRoads = roads.map { MapRoadStyle.contrast(appearance.casing, $0) }
            func list(_ values: [Double], _ format: String) -> String { values.map { String(format: format, $0) }.joined(separator: "/") }
            print(String(format: "INFO route %@ %@: accent %06X, route %06X, land %.2f, casing %.2f, roads (major to path) ", name, look, accent, route, land, casing)
                  + "\(list(ratios, "%.2f")), colour difference \(list(differences, "%.0f")), casing to roads \(list(casingRoads, "%.2f"))")
            expect((route == accent) == (name != "graphite"), "\(name) \(look): only a grey accent is changed for the route")
            // A coloured accent is told apart by its hue, a grey one can only be told apart by its lightness.
            if name == "graphite" {
                expect(ratios.min()! >= 1.8, "graphite \(look): the route is much darker or lighter than every road tier (\(ratios))")
            } else {
                expect(differences.min()! >= 25, "\(name) \(look): the route's colour is far from every road tier (\(differences))")
            }
            // Text on an accent fill: white as in macOS, black only on the light accents where white is below 3:1.
            let onAccent = MapRoadStyle.onAccent(accent)
            let white = MapRoadStyle.contrast(0xFFFFFF, accent), black = MapRoadStyle.contrast(0x000000, accent)
            print("INFO on accent \(name) \(look): " + String(format: "%06X, white %.2f, black %.2f, uses ", accent, white, black)
                  + (onAccent == 0 ? "black" : "white") + String(format: " %.2f", MapRoadStyle.contrast(onAccent, accent)))
            let usesBlack = ["yellow", "orange", "green"].contains(name) || (name == "graphite" && !isDark)
            expect(onAccent == (usesBlack ? 0x000000 : 0xFFFFFF), "\(name) \(look): the text on the accent is \(usesBlack ? "black" : "white")")
            expect(MapRoadStyle.contrast(onAccent, accent) >= 3, "\(name) \(look): text on the accent is at least 3:1")
            guard name == "blue" || name == "graphite" else { continue }
            expect(land >= 2.9 && casing >= 3, "\(name) \(look): the route stands out from the land (\(land)) and its casing (\(casing))")
            expect(casingRoads[RoadTier.major.rawValue] >= 4.5 && casingRoads.min()! >= 2, "\(look): the casing separates the route from the roads (\(casingRoads))")
            // Accent-coloured text on the window background and the cards.
            let text = MapRoadStyle.accentText(accent, isDark: isDark)
            let backgrounds: [UInt32] = isDark ? [0x1C1C1E, 0x262628, 0x2C2C2E] : [0xFFFFFF, 0xF7F7F7]
            let readable = backgrounds.map { MapRoadStyle.contrast(text, $0) }
            print("INFO accent text \(name) \(look): " + String(format: "%06X, ", text) + "on the window backgrounds \(list(readable, "%.2f"))")
            expect(readable.min()! >= 4.5, "\(name) \(look): accent text is at least 4.5:1 (\(readable))")
        }
    }
    // Every accent there can be: the contrast depends on the luminance only, so the greys cover the whole range.
    let weakest = (UInt32(0)...255).map { MapRoadStyle.contrast(MapRoadStyle.onAccent($0 * 0x010101), $0 * 0x010101) }.min()!
    expect(weakest >= 3, "text on any accent is at least 3:1 (\(weakest))")
    expect(MapRoadStyle.mix(0xFFFFFF, over: 0x000000, share: 0.5) == 0x808080 && MapRoadStyle.mix(0x123456, over: 0xFFFFFF, share: 1) == 0x123456, "colour mixing")
    print("PASS route over roads: accent colours against the land, the casing and the roads")
}

/// Renders the tiles `camera` shows (the scheduler, as the app does) and waits until the view is fully tiled.
@MainActor
private func renderTiles(_ scheduler: RoadTileScheduler, scene: ProvinceMapScene, camera: MapCamera, size: CGSize) async {
    scheduler.update(scene: scene, camera: camera, viewSize: size)
    await scheduler.waitUntilIdle()
}

private final class CheckpointGate: @unchecked Sendable {
    private let lock = NSLock()
    private var reachedCount = 0
    private var cancelledAfterGate = 0
    var reached: Bool { lock.lock(); defer { lock.unlock() }; return reachedCount > 0 }
    var sawCancellation: Bool { lock.lock(); defer { lock.unlock() }; return cancelledAfterGate > 0 }
    /// Called from inside a render at its checkpoint: blocks until the surrounding task is cancelled (or a safety timeout).
    func waitForCancellation() {
        lock.lock(); reachedCount += 1; lock.unlock()
        let deadline = Date().addingTimeInterval(10)
        while !Task.isCancelled, Date() < deadline { usleep(1_000) }
        lock.lock(); if Task.isCancelled { cancelledAfterGate += 1 }; lock.unlock()
    }
}

private final class KeyLog: @unchecked Sendable {
    private let lock = NSLock()
    private var startedKeys: [RoadTileKey] = []
    private var cancelledKeys: [RoadTileKey] = []
    func add(_ key: RoadTileKey) { lock.lock(); startedKeys.append(key); lock.unlock() }
    func markCancelled(_ key: RoadTileKey) { lock.lock(); cancelledKeys.append(key); lock.unlock() }
    var started: [RoadTileKey] { lock.lock(); defer { lock.unlock() }; return startedKeys }
    var cancelled: [RoadTileKey] { lock.lock(); defer { lock.unlock() }; return cancelledKeys }
}

private final class CountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

@MainActor
private func testRoadTiles(routingDirectory: URL) async throws {
    // Levels and geometry.
    expect(RoadTiles.levels == [5, 10, 20, 40, 80], "tile levels are 5, 10, 20, 40 and 80 m/px")
    expect(RoadTiles.levelIndex(forMetersPerPixel: 4.99) == nil && RoadTiles.levelIndex(forMetersPerPixel: 5) == 0
           && RoadTiles.levelIndex(forMetersPerPixel: 7) == 0 && RoadTiles.levelIndex(forMetersPerPixel: 7.2) == 1
           && RoadTiles.levelIndex(forMetersPerPixel: 14) == 1 && RoadTiles.levelIndex(forMetersPerPixel: 15) == 2
           && RoadTiles.levelIndex(forMetersPerPixel: 28) == 2 && RoadTiles.levelIndex(forMetersPerPixel: 29) == 3
           && RoadTiles.levelIndex(forMetersPerPixel: 56) == 3 && RoadTiles.levelIndex(forMetersPerPixel: 57) == 4
           && RoadTiles.levelIndex(forMetersPerPixel: 99.9) == 4 && RoadTiles.levelIndex(forMetersPerPixel: 100) == nil, "tile level selection: 5 up to 100 m/px, the nearest level in the logarithm")
    expect(MapRoadStyle.detailBoost(metersPerPixel: 2) == 1.6 && MapRoadStyle.detailBoost(metersPerPixel: 4.9) == 1.25 && MapRoadStyle.detailBoost(metersPerPixel: RoadTiles.levels[0]) == 1.25
           && RoadTiles.levels.dropFirst().allSatisfy { MapRoadStyle.detailBoost(metersPerPixel: CGFloat($0)) == 1 }, "the first tile level continues the vector map's widened strokes")
    expect(RoadTiles.minimumMetersPerPixel == RoadTiles.levels[0] && RoadTiles.maximumMetersPerPixel == RoadFarRaster.minimumMetersPerPixel, "tiles take over where the vector map ends and give way where the province rasters start")
    expect(RoadTiles.tileMeters(level: 0) == 1_280 && RoadTiles.tileMeters(level: 1) == 2_560 && RoadTiles.tileMeters(level: 4) == 20_480, "tile sides in metres")
    // Display scale: tile resolution and the most tiles one view may need under the 64 MiB budget (with 1.5x headroom).
    expect(RoadTiles.scale(forDisplayScale: 1) == 1 && RoadTiles.scale(forDisplayScale: 2) == 2 && RoadTiles.scale(forDisplayScale: 1.5) == 2
           && RoadTiles.scale(forDisplayScale: 3) == 3 && RoadTiles.scale(forDisplayScale: 5) == RoadTiles.maximumScale && RoadTiles.scale(forDisplayScale: .nan) == 1
           && RoadTiles.scale(forDisplayScale: 0.5) == 1, "tile scale follows the display's backing scale")
    expect(RoadTiles.tileBytes(scale: 1) == 65_536 && RoadTiles.tileBytes(scale: 2) == 262_144, "a tile is 64 KiB at 1x and 256 KiB at 2x")
    expect(RoadTiles.maximumTilesPerView(scale: 1) == 682 && RoadTiles.maximumTilesPerView(scale: 2) == 170 && RoadTiles.maximumTilesPerView(scale: 3) == 75, "the views the budget guarantees: 682 / 170 / 75 tiles at 1x / 2x / 3x")
    for scale in 1...RoadTiles.maximumScale {
        expect(Double(RoadTiles.maximumTilesPerView(scale: scale) * RoadTiles.tileBytes(scale: scale)) * RoadTiles.viewHeadroom <= Double(RoadTileBudget.defaultLimitBytes), "the tiles of a view at \(scale)x fit the budget at 1.5x")
    }
    // The levels nest: a level-1 tile is exactly four level-0 tiles.
    let big = RoadTiles.rect(of: RoadTileKey(level: 1, column: -3, row: 2))
    let small = (0..<2).flatMap { dy in (0..<2).map { dx in RoadTiles.rect(of: RoadTileKey(level: 0, column: Int32(-6 + dx), row: Int32(4 + dy))) } }
    expect(small.reduce(CGRect.null) { $0.union($1) } == big && small.allSatisfy { big.contains($0) }, "tile levels nest")
    let visible = CGRect(x: -3_000, y: 1_000, width: 12_000, height: 7_000)
    let keys = RoadTiles.keys(visible: visible, level: 1)
    let covered = keys.reduce(CGRect.null) { $0.union(RoadTiles.rect(of: $1)) }
    expect(covered.contains(visible) && Set(keys).count == keys.count, "the tiles cover the view")
    let distances = keys.map { hypot(RoadTiles.rect(of: $0).midX - visible.midX, RoadTiles.rect(of: $0).midY - visible.midY) }
    expect(distances == distances.sorted(), "tiles are ordered from the middle of the view outwards")
    expect(RoadTiles.keys(visible: CGRect(x: 0, y: 0, width: 1e9, height: 1e9), level: 0).isEmpty, "an absurd view asks for no tiles")

    // Cache: bounded in bytes, least recently used first, a use refreshes a tile.
    let province = try await ProvinceCache(directory: routingDirectory).province(for: "TR-39")
    let scene = ProvinceMapScene(province: province)
    let index = scene.index
    let dense = index.fineCellCounts().max { $0.perTier.reduce(0, +) < $1.perTier.reduce(0, +) }!
    let middle = CGPoint(x: dense.rect.midX, y: dense.rect.midY)
    func key(at point: CGPoint, level: Int, scale: Int = 1) -> RoadTileKey {
        let side = RoadTiles.tileMeters(level: level)
        return RoadTileKey(level: level, column: Int32(floor(Double(point.x) / side)), row: Int32(floor(Double(point.y) / side)), scale: scale)
    }
    guard let first = RoadTileRenderer.render(key: key(at: middle, level: 0), index: index) else { fail("a tile must render") }
    expect(first.image.width == 256 && first.image.height == 256 && first.image.bitsPerPixel == 8 && first.image.isMask && first.byteCount == 65_536,
           "a tile is a 256x256 8-bit alpha mask (\(first.byteCount) bytes), not RGBA")
    let lru = RoadTileCache(limitBytes: 3 * first.byteCount)
    var keysInserted: [RoadTileKey] = []
    for column in 0..<5 {
        let tile = RoadTile(key: RoadTileKey(level: 0, column: Int32(column), row: 0), image: first.image, edgeCount: 0, renderSeconds: 0)
        lru.insert(tile)
        keysInserted.append(tile.key)
        if column == 2 { _ = lru.tile(for: keysInserted[0]) }   // use the oldest: it must survive the next eviction
    }
    expect(lru.count == 3 && lru.byteCount <= lru.limitBytes, "the cache holds at most its byte limit (\(lru.count) tiles, \(lru.byteCount) bytes)")
    expect(lru.contains(keysInserted[0]) && !lru.contains(keysInserted[1]) && !lru.contains(keysInserted[2]) && lru.contains(keysInserted[3]) && lru.contains(keysInserted[4]),
           "least recently used tiles are evicted first, a used one stays")
    expect(RoadTileBudget.defaultLimitBytes == 64 * 1_024 * 1_024 && scene.tiles.limitBytes == RoadTileBudget.defaultLimitBytes, "the scene cache counts against one 64 MiB budget")

    let reference = ReferenceEdges(graph: province.graph, plane: scene.plane)
    // Content: every edge of every tier inside a dense tile is inked (no thinning, no fill), the orientation is right, and a major road is opaque.
    for (level, scale) in [(0, 1), (1, 1), (2, 1), (4, 1), (0, 2), (3, 2)] {
        let tileKey = key(at: middle, level: level, scale: scale), tileSide = 256 * scale
        guard let tile = RoadTileRenderer.render(key: tileKey, index: index), let data = tile.image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { fail("tile level \(level) at \(scale)x") }
        let pixel = RoadTiles.levels[level] / Double(scale), rowBytes = tile.image.bytesPerRow
        func alpha(_ x: Int, _ y: Int) -> Int {
            var best = 0
            for dy in -1...1 { for dx in -1...1 where x + dx >= 0 && y + dy >= 0 && x + dx < tileSide && y + dy < tileSide { best = max(best, Int(bytes[(y + dy) * rowBytes + x + dx])) } }
            return best
        }
        var inside = 0, inked = 0, strong = 0, longOnes = 0
        for edge in 0..<reference.edgeCount {
            let start = Int(reference.offsets[edge]), end = Int(reference.offsets[edge + 1])
            let points = reference.points[start..<end]
            let box = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            guard tile.rect.insetBy(dx: 3 * pixel, dy: 3 * pixel).contains(box.origin), tile.rect.insetBy(dx: 3 * pixel, dy: 3 * pixel).contains(CGPoint(x: box.maxX, y: box.maxY)) else { continue }
            inside += 1
            let a = reference.points[start], b = reference.points[start + 1]
            let px = Int(((Double(a.x) + Double(b.x)) / 2 - Double(tile.rect.minX)) / pixel), py = Int(((Double(a.y) + Double(b.y)) / 2 - Double(tile.rect.minY)) / pixel)
            if alpha(px, py) > 0 { inked += 1 }
            let length = Double(hypot(a.x - b.x, a.y - b.y))
            if length >= 2 * pixel { longOnes += 1; if alpha(px, py) >= Int(RoadFarRaster.inkThreshold) { strong += 1 } }
        }
        expect(tile.image.width == tileSide && tile.image.height == tileSide && tile.image.bitsPerPixel == 8 && tile.image.isMask && tile.byteCount == RoadTiles.tileBytes(scale: scale), "a tile is a \(tileSide)x\(tileSide) 8-bit alpha mask (\(tile.byteCount) bytes)")
        expect(inside >= 20, "level \(Int(RoadTiles.levels[level])) m/px at \(scale)x: enough edges in the tile to test (\(inside))")
        expect(inked == inside, "level \(Int(RoadTiles.levels[level])) m/px at \(scale)x: every edge of every tier in the tile is drawn (\(inked) of \(inside); no thinning)")
        expect(strong == longOnes, "level \(Int(RoadTiles.levels[level])) m/px at \(scale)x: every edge of at least two pixels is clearly inked (\(strong) of \(longOnes))")
        // Orientation: the number of ink pixels per row (and per column) follows the number of edge midpoints per row (column) in the tile,
        // and clearly better than the flipped profile (north is row 0, west is column 0).
        var expectedRowProfile = [Double](repeating: 0, count: tileSide), expectedColumnProfile = [Double](repeating: 0, count: tileSide)
        var inkRowProfile = [Double](repeating: 0, count: tileSide), inkColumnProfile = [Double](repeating: 0, count: tileSide)
        for edge in 0..<reference.edgeCount {
            let a = reference.points[Int(reference.offsets[edge])], b = reference.points[Int(reference.offsets[edge]) + 1]
            let mx = (Double(a.x) + Double(b.x)) / 2, my = (Double(a.y) + Double(b.y)) / 2
            guard tile.rect.contains(CGPoint(x: mx, y: my)) else { continue }
            expectedColumnProfile[min(tileSide - 1, Int((mx - Double(tile.rect.minX)) / pixel))] += 1
            expectedRowProfile[min(tileSide - 1, Int((my - Double(tile.rect.minY)) / pixel))] += 1
        }
        for y in 0..<tileSide { for x in 0..<tileSide where bytes[y * rowBytes + x] >= RoadFarRaster.inkThreshold { inkRowProfile[y] += 1; inkColumnProfile[x] += 1 } }
        func correlation(_ a: [Double], _ b: [Double]) -> Double {
            let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
            var cov = 0.0, va = 0.0, vb = 0.0
            for (x, y) in zip(a, b) { cov += (x - ma) * (y - mb); va += (x - ma) * (x - ma); vb += (y - mb) * (y - mb) }
            return cov / max((va * vb).squareRoot(), 1e-12)
        }
        let rowFit = correlation(inkRowProfile, expectedRowProfile), rowFlipped = correlation(inkRowProfile, expectedRowProfile.reversed())
        let columnFit = correlation(inkColumnProfile, expectedColumnProfile), columnFlipped = correlation(inkColumnProfile, expectedColumnProfile.reversed())
        let minimumFit = level == 0 ? 0.25 : 0.5   // the 1.28 km tile of the first level holds few features per row and column
        expect(rowFit > minimumFit && rowFit > rowFlipped + 0.1 && columnFit > minimumFit && columnFit > columnFlipped + 0.1,
               "level \(Int(RoadTiles.levels[level])) m/px at \(scale)x: orientation: row profile correlates \(String(format: "%.2f", rowFit)) (flipped \(String(format: "%.2f", rowFlipped))), column profile \(String(format: "%.2f", columnFit)) (flipped \(String(format: "%.2f", columnFlipped)))")
        print("INFO tile level \(Int(RoadTiles.levels[level])) m/px at \(scale)x around the densest cell: \(inside) edges inside, \(tile.edgeCount) stroked, \(String(format: "%.0f", tile.renderSeconds * 1000)) ms")
    }
    // Opacity: a tile with a major road holds fully opaque pixels; lighter tiers cap below that.
    if let majorEdge = index.edgeIDs(touching: scene.bounds, tier: .major).first {
        var points: [CGPoint] = [], scratch: [GeoPoint] = []
        index.appendProjected(feature: Int(majorEdge), tolerance: 0, to: &points, scratch: &scratch)
        if let tile = RoadTileRenderer.render(key: key(at: points[0], level: 1), index: index), let data = tile.image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) {
            let top = (0..<(tile.image.bytesPerRow * 256)).map { bytes[$0] }.max() ?? 0
            expect(top >= 250, "a tile with a major road has opaque pixels (max alpha \(top))")
        }
    }

    // Scheduler: renders the view's tiles nearest first, the vector map is only the placeholder, and a ready view needs no vector plan.
    let scheduler = RoadTileScheduler()
    let size = CGSize(width: 773, height: 418)
    let camera = MapCamera(center: middle, scale: 1 / 25)
    var readyCalls = 0
    scheduler.onTileReady = { readyCalls += 1 }
    let before = MapRoadLayer.make(scene: scene, camera: camera, size: size)
    expect(before.usesTiles && before.tiles.isEmpty && !before.pendingTileRects.isEmpty && !before.vectorDraws.isEmpty, "before the tiles are ready the vector plan is the placeholder")
    await renderTiles(scheduler, scene: scene, camera: camera, size: size)
    let ready = MapRoadLayer.make(scene: scene, camera: camera, size: size)
    expect(ready.usesTiles && ready.pendingTileRects.isEmpty && ready.tiles.count == RoadTiles.keys(visible: camera.visibleBounds(in: size), level: RoadTiles.levelIndex(forMetersPerPixel: 25)!).count
           && ready.vectorDraws.isEmpty && ready.plan.draws.isEmpty, "with every tile of the view ready the vector plan is empty")
    expect(scheduler.isIdle && scheduler.completedCount == ready.tiles.count && readyCalls == ready.tiles.count && scheduler.cancelledCount == 0, "every needed tile was rendered once (\(scheduler.completedCount))")
    expect(scene.tiles.count == ready.tiles.count && scene.tiles.byteCount == ready.tiles.count * 65_536, "tile memory is 64 KiB per tile (\(scene.tiles.byteCount) bytes)")
    // A second update for the same view renders nothing; a one-tile pan renders only the new tiles.
    scheduler.update(scene: scene, camera: camera, viewSize: size)
    expect(scheduler.isIdle && scheduler.completedCount == ready.tiles.count, "an unchanged view renders nothing again")
    let ownLayer = MapRoadLayer.make(scene: scene, camera: camera, size: size)
    let wanted = reference.coverage(camera: camera, size: size, cells: 64)
    let missing = RoadCoverage.drawn(layer: ownLayer, scene: scene, camera: camera, size: size, cells: 64).missing(comparedTo: wanted).count
    expect(Double(missing) <= 0.05 * Double(wanted.coveredCount), "Kirklareli centre at 25 m/px with tiles: \(missing) of \(wanted.coveredCount) squares empty on 64x64")

    // Cancellation: a render in flight is cancelled when the camera leaves its tile, when the zoom leaves the tile range and when the
    // province changes; nothing of a cancelled render is installed.
    let slowStarted = CountBox(), slowSawCancel = CountBox()
    let slow = RoadTileScheduler(maxConcurrent: 3) { _, _ in
        slowStarted.increment()
        for _ in 0..<5_000 {
            if Task.isCancelled { slowSawCancel.increment(); return nil }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }
    let farAway = MapCamera(center: CGPoint(x: middle.x + 400_000, y: middle.y), scale: 1 / 25)
    slow.update(scene: scene, camera: MapCamera(center: middle, scale: 1 / 50), viewSize: size)
    for _ in 0..<200 where slowStarted.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
    expect(slowStarted.count == 3 && slow.runningCount == 3, "three renders are in flight (maxConcurrent 3), the rest is queued (\(slowStarted.count))")
    slow.update(scene: scene, camera: MapCamera(center: middle, scale: 1 / 50), viewSize: size)
    expect(slow.runningCount == 3 && slow.cancelledCount == 0, "the same view keeps its renders")
    slow.update(scene: scene, camera: farAway, viewSize: size)   // the tiles of the old view left the view: cancelled
    for _ in 0..<400 where slowSawCancel.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
    expect(slowSawCancel.count >= 3 && slow.cancelledCount >= 3, "tiles that left the view are cancelled (\(slowSawCancel.count) saw it, scheduler counted \(slow.cancelledCount))")
    let cancelledBefore = slow.cancelledCount
    slow.update(scene: scene, camera: MapCamera(center: farAway.center, scale: 1 / 4), viewSize: size)   // below 5 m/px: no tiles at all
    expect(slow.isIdle && slow.cancelledCount > cancelledBefore, "leaving the tile zoom range cancels everything")
    slow.update(scene: scene, camera: MapCamera(center: middle, scale: 1 / 50), viewSize: size)   // tiles of this view were never installed: they render again
    for _ in 0..<200 where slow.runningCount < 3 { try await Task.sleep(for: .milliseconds(5)) }
    expect(slow.runningCount == 3, "renders are in flight again before the province changes")
    let otherScene = ProvinceMapScene(province: province)
    let seen = slowSawCancel.count
    slow.update(scene: otherScene, camera: MapCamera(center: .zero, scale: 1 / 1_000), viewSize: size)   // another province (scene) and no tiles at that zoom
    for _ in 0..<400 where slowSawCancel.count < seen + 1 { try await Task.sleep(for: .milliseconds(5)) }
    expect(slowSawCancel.count > seen && slow.isIdle, "a province change cancels the renders in flight")
    expect(scene.tiles.count == ready.tiles.count && otherScene.tiles.count == 0, "cancelled renders installed nothing")

    // A render cancelled midway (from inside the renderer, after 1,024 edges) returns nothing and installs nothing, with the real renderer.
    let dense80 = key(at: middle, level: 4)
    let reached = CountBox()
    let midway = Task { () -> RoadTile? in
        RoadTileRenderer.render(key: dense80, index: index) { count in
            if count >= 1_024 { reached.increment(); withUnsafeCurrentTask { $0?.cancel() } }
        }
    }
    let midwayTile = await midway.value
    expect(reached.count >= 1 && midwayTile == nil, "a tile render cancelled midway (checkpoint at 1,024 edges: \(reached.count)) returns nothing")
    let gate = CheckpointGate()
    let midScene = ProvinceMapScene(province: province)
    let gated = RoadTileScheduler(maxConcurrent: 1) { key, index in
        RoadTileRenderer.render(key: key, index: index) { count in if count >= 1_024 { gate.waitForCancellation() } }
    }
    var gatedReady = 0
    gated.onTileReady = { gatedReady += 1 }
    gated.update(scene: midScene, camera: MapCamera(center: middle, scale: 1 / 80), viewSize: CGSize(width: 200, height: 200))
    for _ in 0..<2_000 where !gate.reached { try await Task.sleep(for: .milliseconds(5)) }
    expect(gate.reached, "the scheduled render reached its checkpoint (the densest tile has more than 1,024 edges)")
    gated.update(scene: midScene, camera: MapCamera(center: middle, scale: 1 / 4), viewSize: CGSize(width: 200, height: 200))   // leaves the zoom range: cancelled midway
    for _ in 0..<2_000 where !gate.sawCancellation { try await Task.sleep(for: .milliseconds(5)) }
    await gated.waitUntilIdle()
    try await Task.sleep(for: .milliseconds(100))
    expect(gate.sawCancellation && gated.cancelledCount == 1 && gated.completedCount == 0 && gatedReady == 0 && midScene.tiles.count == 0,
           "a scheduled tile render cancelled midway installs nothing (completed \(gated.completedCount), cached \(midScene.tiles.count))")
    // Retina: tiles are rendered at the display's backing scale (512 px on 2x), again when the scale changes, and a tile of the other
    // scale is drawn until the new one is ready.
    let retinaScene = ProvinceMapScene(province: province)
    let retina = RoadTileScheduler()
    retina.update(scene: retinaScene, camera: camera, viewSize: size, displayScale: 2)
    await retina.waitUntilIdle()
    let retinaLayer = MapRoadLayer.make(scene: retinaScene, camera: camera, size: size, displayScale: 2)
    let retinaCount = retinaLayer.tiles.count
    expect(retinaLayer.usesTiles && retinaLayer.pendingTileRects.isEmpty && retinaCount > 0
           && retinaLayer.tiles.allSatisfy { $0.key.scale == 2 && $0.image.width == 512 && $0.image.height == 512 && $0.byteCount == 262_144 },
           "on a 2x display the tiles are 512x512 px, 256 KiB each (\(retinaCount) tiles)")
    expect(retinaScene.tiles.byteCount == retinaCount * 262_144 && retina.completedCount == retinaCount, "2x tiles are accounted at 256 KiB")
    let retinaMissing = RoadCoverage.drawn(layer: retinaLayer, scene: retinaScene, camera: camera, size: size, cells: 64).missing(comparedTo: wanted).count
    expect(Double(retinaMissing) <= 0.05 * Double(wanted.coveredCount), "Kirklareli centre at 25 m/px with 2x tiles: \(retinaMissing) of \(wanted.coveredCount) squares empty on 64x64")
    retina.update(scene: retinaScene, camera: camera, viewSize: size, displayScale: 1)   // the window moves to a 1x display
    expect(!retina.isIdle, "a change of the display scale renders the view again")
    await retina.waitUntilIdle()
    let oneX = MapRoadLayer.make(scene: retinaScene, camera: camera, size: size, displayScale: 1)
    expect(oneX.pendingTileRects.isEmpty && oneX.tiles.count == retinaCount && oneX.tiles.allSatisfy { $0.key.scale == 1 && $0.image.width == 256 } && retina.completedCount == 2 * retinaCount,
           "after the move the view is tiled at 1x (completed \(retina.completedCount))")
    retina.update(scene: retinaScene, camera: camera, viewSize: size, displayScale: 2)   // and back: the 2x tiles are still cached
    expect(retina.isIdle && retina.completedCount == 2 * retinaCount, "moving back renders nothing: the tiles of both scales are cached")
    let fallbackScene = ProvinceMapScene(province: province)
    retina.update(scene: fallbackScene, camera: camera, viewSize: size, displayScale: 1)
    await retina.waitUntilIdle()
    let fallback = MapRoadLayer.make(scene: fallbackScene, camera: camera, size: size, displayScale: 2)
    expect(fallback.pendingTileRects.isEmpty && fallback.tiles.count == retinaCount && fallback.tiles.allSatisfy { $0.key.scale == 1 },
           "while the 2x tiles are missing the 1x tiles are drawn (no vector flash)")
    retina.update(scene: fallbackScene, camera: camera, viewSize: size, displayScale: 2)
    expect(!retina.isIdle, "the 2x tiles of the new scale are rendered")
    await retina.waitUntilIdle()
    expect(MapRoadLayer.make(scene: fallbackScene, camera: camera, size: size, displayScale: 2).tiles.allSatisfy { $0.key.scale == 2 }, "and replace the fallback")
    // A scale change cancels the renders in flight at the old scale.
    let log = KeyLog()
    let scaleSlow = RoadTileScheduler(maxConcurrent: 3) { key, _ in
        log.add(key)
        for _ in 0..<5_000 {
            if Task.isCancelled { log.markCancelled(key); return nil }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }
    let scaleScene = ProvinceMapScene(province: province)
    scaleSlow.update(scene: scaleScene, camera: camera, viewSize: size, displayScale: 2)
    for _ in 0..<200 where log.started.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
    expect(log.started.count == 3 && log.started.allSatisfy { $0.scale == 2 }, "three 2x renders are in flight")
    scaleSlow.update(scene: scaleScene, camera: camera, viewSize: size, displayScale: 1)
    for _ in 0..<400 where log.cancelled.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
    for _ in 0..<200 where log.started.count < 6 { try await Task.sleep(for: .milliseconds(5)) }
    expect(log.cancelled.count == 3 && log.cancelled.allSatisfy { $0.scale == 2 } && log.started.dropFirst(3).allSatisfy { $0.scale == 1 },
           "a scale change cancels the 2x renders and starts 1x renders (cancelled \(log.cancelled.count))")
    scaleSlow.cancelAll()

    // Shared byte budget across scenes: non-current scenes are evicted first, the current view is never evicted.
    func fakeTile(_ column: Int, _ row: Int, scale: Int = 1, image: CGImage = first.image) -> RoadTile {
        RoadTile(key: RoadTileKey(level: 0, column: Int32(column), row: Int32(row), scale: scale), image: image, edgeCount: 0, renderSeconds: 0)
    }
    let unit = first.byteCount
    let shared = RoadTileBudget(limitBytes: 10 * unit)
    let cacheA = shared.makeCache(), cacheB = shared.makeCache()
    for column in 0..<6 { cacheA.insert(fakeTile(column, 0)) }
    let viewOne = (0..<4).map { fakeTile($0, 1).key }
    cacheB.markCurrent(keys: viewOne)
    for key in viewOne { cacheB.insert(fakeTile(Int(key.column), 1)) }
    expect(cacheA.count == 6 && cacheB.count == 4 && shared.byteCount == 10 * unit, "two scenes share one budget (\(shared.byteCount / unit) of 10 tiles)")
    let viewTwo = (0..<8).map { fakeTile($0, 1).key }
    cacheB.markCurrent(keys: viewTwo)
    for key in viewTwo.dropFirst(4) { cacheB.insert(fakeTile(Int(key.column), 1)) }
    expect(cacheB.count == 8 && cacheA.count == 2 && shared.byteCount == 10 * unit, "the current scene grows: the other scene gives way (A \(cacheA.count), B \(cacheB.count))")
    expect(!cacheA.contains(fakeTile(0, 0).key) && !cacheA.contains(fakeTile(3, 0).key) && cacheA.contains(fakeTile(4, 0).key) && cacheA.contains(fakeTile(5, 0).key), "the other scene's least recently used tiles go first")
    for column in 100..<103 { cacheB.insert(fakeTile(column, 5)) }   // tiles of the previous view of the current scene
    expect(cacheA.count == 0 && cacheB.count == 10 && viewTwo.allSatisfy { cacheB.contains($0) } && shared.byteCount == 10 * unit,
           "then the current scene's tiles outside the view; the view's 8 tiles stay (A \(cacheA.count), B \(cacheB.count))")
    cacheB.resignCurrent()
    cacheA.insert(fakeTile(0, 9))
    expect(shared.byteCount <= 10 * unit && cacheA.contains(fakeTile(0, 9).key), "without a current scene the budget still holds and evicts by use")
    cacheB.removeAll()
    expect(cacheB.count == 0 && shared.byteCount == unit, "removing a scene's tiles frees its bytes")
    // The scene's cache gives its bytes back when the scene goes away.
    let leaving = shared.makeCache()
    leaving.insert(fakeTile(0, 0))
    let withLeaving = shared.byteCount
    do {
        let transient = shared.makeCache()
        transient.insert(fakeTile(1, 1))
        withExtendedLifetime(transient) { expect(shared.byteCount == withLeaving + unit, "a second scene is counted") }
    }
    expect(shared.byteCount == withLeaving, "a released scene's tiles leave the budget")

    // The real budget: the current view's tiles at 2x, 170 of them (the 1.5x guarantee), always fit, however full the budget is with other scenes.
    guard let tile2x = RoadTileRenderer.render(key: key(at: middle, level: 1, scale: 2), index: index) else { fail("a 2x tile must render") }
    let realBudget = RoadTileBudget()
    let staleScene = realBudget.makeCache(), currentScene = realBudget.makeCache()
    for i in 0..<256 { staleScene.insert(fakeTile(i, 0, scale: 2, image: tile2x.image)) }   // the budget is full of the other scene
    expect(realBudget.byteCount == RoadTileBudget.defaultLimitBytes && staleScene.count == 256, "64 MiB hold 256 tiles of 256 KiB")
    let maxView = RoadTiles.maximumTilesPerView(scale: 2)
    let maxKeys = (0..<maxView).map { fakeTile($0 % 17, 100 + $0 / 17, scale: 2).key }
    currentScene.markCurrent(keys: maxKeys)
    for key in maxKeys { currentScene.insert(fakeTile(Int(key.column), Int(key.row), scale: 2, image: tile2x.image)) }
    expect(currentScene.count == maxView && maxKeys.allSatisfy { currentScene.contains($0) } && staleScene.count == 256 - maxView
           && realBudget.byteCount <= RoadTileBudget.defaultLimitBytes, "170 tiles of the current view at 2x fit; the other scene lost \(maxView) tiles (kept \(staleScene.count))")
    // The largest window that is guaranteed (worst case: a tile is 181 pt wide on screen at the top of a level, tiles at an unlucky offset),
    // and what a bigger window gets.
    func worstCaseTiles(width: Double, height: Double) -> Int { (Int(ceil(width / 181.02)) + 1) * (Int(ceil(height / 181.02)) + 1) }
    func largestWindow(scale: Int) -> (width: Double, height: Double) {
        var low = 100.0, high = 20_000.0   // 16:9 windows of this width
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if worstCaseTiles(width: mid, height: mid * 9 / 16) <= RoadTiles.maximumTilesPerView(scale: scale) { low = mid } else { high = mid }
        }
        return (low.rounded(.down), (low * 9 / 16).rounded(.down))
    }
    let window2x = largestWindow(scale: 2), window1x = largestWindow(scale: 1)
    print("INFO guaranteed 16:9 windows (worst case, 181 pt tiles): 2x tiles up to \(Int(window2x.width))x\(Int(window2x.height)) pt, 1x tiles up to \(Int(window1x.width))x\(Int(window1x.height)) pt")
    expect(window2x.width >= 2_560 && window1x.width >= 5_120, "the guaranteed windows cover 2560x1440 pt at 2x and 5120x2880 pt at 1x")
    // The limit against the real planner: at the top of each level (the smallest tiles on screen: 7.05, 14.1, 28.2 and 56.5 m/px) and every tile offset
    // (the view slides over one tile in 14 steps in x and y), a window of the guaranteed size gets 2x tiles; a window 15 % larger exceeds the limit at some offset.
    func slides(width: Double, height: Double, mpp: Double) -> [RoadTilePlan?] {
        let level = RoadTiles.levelIndex(forMetersPerPixel: mpp)!
        let side = RoadTiles.tileMeters(level: level)
        var plans: [RoadTilePlan?] = []
        for dx in 0..<14 { for dy in 0..<14 {
            let center = CGPoint(x: Double(dx) / 14 * side, y: Double(dy) / 14 * side)
            plans.append(RoadTiles.plan(visible: MapCamera(center: center, scale: CGFloat(1 / mpp)).visibleBounds(in: CGSize(width: width, height: height)), metersPerPixel: mpp, displayScale: 2))
        } }
        return plans
    }
    for mpp in [7.05, 14.1, 28.2, 56.5] {
        let inside = slides(width: window2x.width, height: window2x.height, mpp: mpp)
        expect(inside.allSatisfy { $0?.scale == 2 && !($0?.keys.isEmpty ?? true) && ($0?.keys.count ?? 999) <= RoadTiles.maximumTilesPerView(scale: 2) },
               "a \(Int(window2x.width))x\(Int(window2x.height)) pt window gets 2x tiles at \(mpp) m/px at every tile offset (most tiles \(inside.compactMap { $0?.keys.count }.max() ?? 0) of 170)")
        let outside = slides(width: window2x.width * 1.15, height: window2x.height * 1.15, mpp: mpp)
        expect(outside.contains { $0?.scale == 1 }, "a 15 % larger window falls back to 1x tiles at some offset at \(mpp) m/px")
    }
    func plan(width: Double, height: Double, displayScale: Double) -> RoadTilePlan? {
        RoadTiles.plan(visible: MapCamera(center: middle, scale: 1 / 28).visibleBounds(in: CGSize(width: width, height: height)), metersPerPixel: 28, displayScale: displayScale)
    }
    expect(plan(width: 2_560, height: 1_440, displayScale: 2)?.scale == 2 && !(plan(width: 2_560, height: 1_440, displayScale: 2)?.keys.isEmpty ?? true), "a 2560x1440 pt window gets 2x tiles")
    let bigPlan = plan(width: 5_120, height: 2_880, displayScale: 2)
    expect(bigPlan?.scale == 1 && !(bigPlan?.keys.isEmpty ?? true), "a 5120x2880 pt window needs more than 170 tiles: it gets 1x tiles (\(bigPlan?.keys.count ?? 0) tiles)")
    let hugePlan = plan(width: 8_000, height: 4_500, displayScale: 2)
    expect(hugePlan?.keys.isEmpty == true, "a window beyond the 1x limit gets no tiles: the map shows the vector map")
    expect(plan(width: 1_000, height: 600, displayScale: 2).map { $0.keys.allSatisfy { $0.scale == 2 } } == true && RoadTiles.plan(visible: CGRect(x: 0, y: 0, width: 1_000, height: 1_000), metersPerPixel: 4.9, displayScale: 2) == nil, "no plan below 5 m/px")

    print("PASS road tiles: levels (5/10/20/40/80 m/px) and nesting, 8-bit masks at 1x and 2x, every feature of every tier drawn, orientation, display-scale rendering, shared byte budget, scheduler (nearest first, vector placeholder, cancellation on pan/zoom/province/scale change and midway)")
}

// MARK: - Results browser (selection, camera, map scene)

@MainActor
private func testResultsBrowser(routingDirectory: URL) async throws {
    let drawing = DrawingModel()
    drawing.applyTemplate(.heart)
    guard let shape = drawing.normalizedShape else { fail("heart") }
    let request = MatchRequest(provinceCode: "TR-39", provinceName: "Kırklareli", shape: shape, activity: .running,
                               sizing: try ShapeSizing(mode: .routeLength, targetKm: 5), strokes: drawing.strokes)
    let cache = ProvinceCache(directory: routingDirectory)
    let run = MatchRunModel(cache: cache)
    run.start(request)
    await run.waitForCompletion()
    guard let results = run.results, results.items.count >= 2 else { fail("need at least two results for the browser test") }

    let browser = ResultsBrowserModel(cache: cache)
    browser.show(results)
    expect(browser.selectedRank == results.items[0].rank && browser.scene == nil && browser.isLoadingScene, "the best result is selected and the scene is loading")
    for _ in 0..<400 where browser.scene == nil { try await Task.sleep(for: .milliseconds(25)) }
    guard let scene = browser.scene, let layers = browser.layers else { fail("the map scene must load") }
    expect(!browser.isLoadingScene && scene.provinceCode == "TR-39" && !scene.boundary.isEmpty, "scene loaded with the province outline")
    expect(layers.route.count > 10 && layers.metrics.totalLength > 500 && layers.start == layers.route.first, "route layers are built in the map plane")
    expect(layers.bounds.width > 100 && layers.bounds.height > 100, "route layers have bounds")
    // The route lies inside the province outline's bounds (plane metres).
    expect(scene.bounds.insetBy(dx: -500, dy: -500).contains(CGPoint(x: layers.bounds.midX, y: layers.bounds.midY)), "the route is inside the province")

    // The camera fits the route once the view size is known.
    let before = browser.camera
    browser.viewSize = CGSize(width: 700, height: 500)
    let fitted = browser.camera
    expect(fitted != before && fitted.visibleBounds(in: browser.viewSize).contains(CGPoint(x: layers.bounds.minX, y: layers.bounds.minY))
           && fitted.visibleBounds(in: browser.viewSize).contains(CGPoint(x: layers.bounds.maxX, y: layers.bounds.maxY)), "the fitted camera shows the whole route")
    browser.zoomIn()
    expect(browser.camera.scale > fitted.scale * 1.5, "zoom in")
    browser.zoomOut()
    browser.zoomOut()
    expect(browser.camera.scale < fitted.scale, "zoom out")
    browser.pan(byView: CGSize(width: 40, height: 40))
    browser.fitRoute()
    expect(browser.camera == fitted, "fit route restores the fitted camera")

    // Selecting another result swaps the layers and refits.
    let other = results.items[1].rank
    browser.select(rank: other)
    expect(browser.selectedRank == other && browser.selectedItem?.rank == other, "select another result")
    expect(browser.layers?.route != layers.route, "the route layer changed")
    browser.select(rank: 999)
    expect(browser.selectedRank == other, "unknown ranks are ignored")
    browser.clear()
    expect(browser.results == nil && browser.layers == nil && browser.scene == nil, "clear forgets everything")

    // The scene store reuses scenes.
    let store = MapSceneStore()
    let province = try await cache.province(for: "TR-39")
    let first = await store.scene(for: province)
    let again = await store.scene(for: province)
    expect(first === again, "the scene store reuses the built scene")

    // A province whose pack is missing: the map says so ("sceneFailed") instead of spinning forever; a failure of a superseded show()
    // does not mark the newer one as failed; a cached scene does not render its rasters again.
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-browser-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try Data(contentsOf: routingDirectory.appendingPathComponent("provinces.json")).write(to: temporary.appendingPathComponent("provinces.json"))
    try Data(contentsOf: routingDirectory.appendingPathComponent("tr-39-kirklareli.ogpx")).write(to: temporary.appendingPathComponent("tr-39-kirklareli.ogpx"))
    let partial = ResultsBrowserModel(cache: ProvinceCache(directory: temporary))   // TR-39 present, TR-12 missing
    // The same real outcome, once claimed for TR-12 (its pack is missing here) and once for TR-39.
    let outcome = try await ShapeMatcher().match(shape: shape, province: try await cache.province(for: "TR-39").matchProvince,
                                                 profile: .foot, size: request.sizing)
    func resultsClaiming(_ code: String, _ name: String) -> MatchResults {
        MatchResults(request: MatchRequest(provinceCode: code, provinceName: name, shape: shape, activity: .running, sizing: request.sizing,
                                           strokes: drawing.strokes), outcome: outcome, elapsedSeconds: 0)
    }
    let missingPack = resultsClaiming("TR-12", "Bingöl"), presentPack = resultsClaiming("TR-39", "Kırklareli")
    expect(!missingPack.items.isEmpty && !presentPack.items.isEmpty, "the outcome has routes to show")
    partial.show(missingPack)
    for _ in 0..<200 where partial.isLoadingScene { try await Task.sleep(for: .milliseconds(20)) }
    expect(partial.sceneFailed && !partial.isLoadingScene && partial.scene == nil, "a missing pack ends in sceneFailed, not an endless spinner")
    partial.show(missingPack)       // fails ...
    partial.show(presentPack)       // ... but is superseded at once by TR-39, which loads
    for _ in 0..<400 where partial.scene == nil { try await Task.sleep(for: .milliseconds(20)) }
    try await Task.sleep(for: .milliseconds(300))
    expect(partial.scene?.provinceCode == "TR-39" && !partial.sceneFailed && !partial.isLoadingScene, "a superseded show()'s failure does not mark the new one failed")
    expect(first.hasFarRasters == false, "a scene has no rasters until they are rendered")
    first.setFarRasters(await RoadFarRaster.renderLevels(index: first.index, bounds: first.bounds))
    expect(first.hasFarRasters, "rendered rasters are installed")
    // Cancelling stops the render and installs nothing (the task is cancelled before the render starts: deterministic).
    let cancelled = Task { () -> [RoadFarRaster] in
        while !Task.isCancelled { await Task.yield() }
        return await RoadFarRaster.renderLevels(index: first.index, bounds: first.bounds)
    }
    cancelled.cancel()
    let cancelledResult = await cancelled.value
    expect(cancelledResult.isEmpty, "a cancelled render returns nothing")
    // Cancelled midway (from inside the render, at its third cell): `render` returns nil, `renderLevels` returns nothing, and the browser installs no rasters.
    let midwayRaster = CountBox()
    let midwayCancelled = Task { () -> [RoadFarRaster] in
        await RoadFarRaster.renderLevels(index: first.index, bounds: first.bounds) { cells in
            if cells >= 3 { midwayRaster.increment(); withUnsafeCurrentTask { $0?.cancel() } }
        }
    }
    let midwayRasters = await midwayCancelled.value
    expect(midwayRasters.isEmpty && midwayRaster.count >= 1, "a raster render cancelled midway (third cell: \(midwayRaster.count)) returns nothing")
    let midwayBrowser = ResultsBrowserModel(cache: cache, rasterRenderer: { index, bounds, scale in
        await RoadFarRaster.renderLevels(index: index, bounds: bounds, scale: scale) { cells in
            if cells >= 3 { midwayRaster.increment(); withUnsafeCurrentTask { $0?.cancel() } }
        }
    })
    let midwayBefore = midwayRaster.count
    midwayBrowser.show(results)
    for _ in 0..<400 where midwayRaster.count == midwayBefore { try await Task.sleep(for: .milliseconds(25)) }
    try await Task.sleep(for: .milliseconds(400))
    expect(midwayRaster.count > midwayBefore && midwayBrowser.scene != nil && midwayBrowser.rasterRevision == 0 && midwayBrowser.scene?.hasFarRasters == false,
           "a raster render cancelled midway installs nothing in the browser's scene (revision \(midwayBrowser.rasterRevision))")
    expect(!midwayBrowser.isRendering, "a raster render that ended without installing anything leaves no job behind (isRendering false)")
    // ... and does not block a later attempt for the same scene and scale: a change of the scale starts a new job, and so does leaving and coming back.
    let retryStarts = CountBox()
    let retryBrowser = ResultsBrowserModel(cache: cache, rasterRenderer: { _, _, _ in retryStarts.increment(); return [] })   // "no level fits"
    retryBrowser.show(results)
    for _ in 0..<400 where retryStarts.count < 1 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(100))
    expect(retryStarts.count == 1 && !retryBrowser.isRendering, "an empty raster result ends the job (started \(retryStarts.count), rendering \(retryBrowser.isRendering))")
    retryBrowser.setActive(false)
    retryBrowser.setActive(true)
    for _ in 0..<400 where retryStarts.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    expect(retryStarts.count == 2, "coming back after an empty result tries again (started \(retryStarts.count))")
    for _ in 0..<200 where retryBrowser.isRendering { try await Task.sleep(for: .milliseconds(10)) }
    retryBrowser.displayScale = 2   // a change of the display scale after an empty result starts a new job as well
    for _ in 0..<400 where retryStarts.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    expect(retryStarts.count == 3, "a change of the display scale after an empty result tries again (started \(retryStarts.count))")
    // A cached scene is not rendered again: showing results of the same province twice installs the rasters once.
    let cachedBrowser = ResultsBrowserModel(cache: cache)
    cachedBrowser.show(results)
    for _ in 0..<400 where cachedBrowser.rasterRevision == 0 { try await Task.sleep(for: .milliseconds(25)) }
    expect(cachedBrowser.rasterRevision == 1 && cachedBrowser.scene?.hasFarRasters == true, "the rasters are rendered once after the scene loads (revision \(cachedBrowser.rasterRevision))")
    cachedBrowser.show(results)
    for _ in 0..<200 where cachedBrowser.scene == nil { try await Task.sleep(for: .milliseconds(25)) }
    try await Task.sleep(for: .milliseconds(600))
    expect(cachedBrowser.rasterRevision == 1 && cachedBrowser.scene?.hasFarRasters == true, "a cached scene is not rendered again (revision \(cachedBrowser.rasterRevision))")

    // Province rasters at the display scale: 2x gets 2x pixels (same level, same bounds), a change of the scale renders them again, the old ones
    // stay until the new ones are installed.
    let scaledBrowser = ResultsBrowserModel(cache: cache)
    scaledBrowser.displayScale = 2
    scaledBrowser.show(results)
    for _ in 0..<400 where scaledBrowser.rasterRevision == 0 { try await Task.sleep(for: .milliseconds(25)) }
    guard let scaledScene = scaledBrowser.scene else { fail("the scene must load") }
    let scaled = scaledScene.debugFarRasters
    expect(scaledBrowser.rasterRevision == 1 && scaledScene.farRasterPixelScale == 2 && !scaled.isEmpty && scaled.allSatisfy { $0.pixelScale == 2 && $0.image.bitsPerPixel == 8 && $0.image.isMask },
           "on a 2x display the province rasters are rendered at 2x (revision \(scaledBrowser.rasterRevision))")
    let plain = await RoadFarRaster.renderLevels(index: scaledScene.index, bounds: scaledScene.bounds)
    // (A pooled level of odd size rounds up at 1x and down at 2x, so sizes and bounds agree to within one 1x pixel.)
    expect(plain.count == scaled.count && zip(plain, scaled).allSatisfy { low, high in
        low.metersPerPixel == high.metersPerPixel && abs(high.image.width - 2 * low.image.width) <= 1 && abs(high.image.height - 2 * low.image.height) <= 1
            && abs(low.bounds.width - high.bounds.width) <= low.metersPerPixel && abs(low.bounds.height - high.bounds.height) <= low.metersPerPixel
            && Double(high.byteCount) >= 3.0 * Double(low.byteCount) && Double(high.byteCount) <= 4.3 * Double(low.byteCount)
    }, "a 2x raster has the levels and bounds of the 1x raster, twice the pixels per side and about four times the bytes")
    // The look is the same at 2x: the mean alpha of the dense cells (the visual density) agrees; the share of "ink" pixels differs because a 2x pixel is smaller.
    let denseCells = scaledScene.index.fineCellCounts().map { (rect: $0.rect, edges: $0.perTier.reduce(0, +)) }.sorted { $0.edges > $1.edges }.prefix(40)
    for (low, high) in zip(plain, scaled) {
        let alphaLow = denseCells.map { low.meanAlpha(in: $0.rect) }.reduce(0, +) / Double(denseCells.count)
        let alphaHigh = denseCells.map { high.meanAlpha(in: $0.rect) }.reduce(0, +) / Double(denseCells.count)
        let inkLow = denseCells.map { low.inkShare(in: $0.rect) }.reduce(0, +) / Double(denseCells.count)
        let inkHigh = denseCells.map { high.inkShare(in: $0.rect) }.reduce(0, +) / Double(denseCells.count)
        print("INFO province raster \(Int(low.metersPerPixel)) m/px dense cells: mean alpha 1x \(String(format: "%.3f", alphaLow)), 2x \(String(format: "%.3f", alphaHigh)); ink pixels 1x \(String(format: "%.2f", inkLow)), 2x \(String(format: "%.2f", inkHigh))")
        expect(alphaLow > 0.02 && alphaHigh >= 0.75 * alphaLow && alphaHigh <= 1.33 * alphaLow, "dense-cell density at \(Int(low.metersPerPixel)) m/px agrees between 1x (\(String(format: "%.3f", alphaLow))) and 2x (\(String(format: "%.3f", alphaHigh)))")
    }
    scaledBrowser.displayScale = 1
    for _ in 0..<400 where scaledScene.farRasterPixelScale != 1 { try await Task.sleep(for: .milliseconds(25)) }
    expect(scaledScene.farRasterPixelScale == 1 && scaledBrowser.rasterRevision == 2 && scaledScene.debugFarRasters.allSatisfy { $0.pixelScale == 1 },
           "moving to a 1x display renders the rasters again (revision \(scaledBrowser.rasterRevision))")
    scaledBrowser.displayScale = 1.0
    try await Task.sleep(for: .milliseconds(200))
    expect(scaledBrowser.rasterRevision == 2, "an unchanged scale renders nothing again")

    // Leaving the results screen (and replacing the scene) cancels the tile renders and the raster render in flight.
    let tileStarts = CountBox(), tileCancels = CountBox(), rasterStarts = CountBox(), rasterCancels = CountBox()
    let slowTiles = RoadTileScheduler(maxConcurrent: 3) { _, _ in
        tileStarts.increment()
        for _ in 0..<5_000 {
            if Task.isCancelled { tileCancels.increment(); return nil }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return nil
    }
    let leaving = ResultsBrowserModel(cache: cache, rasterRenderer: { _, _, _ in
        rasterStarts.increment()
        for _ in 0..<5_000 {
            if Task.isCancelled { rasterCancels.increment(); return [] }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return []
    }, tileScheduler: slowTiles)
    leaving.viewSize = CGSize(width: 773, height: 418)
    leaving.show(results)
    for _ in 0..<400 where leaving.scene == nil { try await Task.sleep(for: .milliseconds(25)) }
    guard let leavingScene = leaving.scene, let leavingLayers = leaving.layers else { fail("the scene must load") }
    leaving.setCamera(MapCamera(center: CGPoint(x: leavingLayers.bounds.midX, y: leavingLayers.bounds.midY), scale: 1 / 25))
    for _ in 0..<400 where slowTiles.runningCount < 3 || rasterStarts.count < 1 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(100))   // the renders of an earlier fitted view (if it was in the tile range) are cancelled by now
    let startsBase = tileStarts.count, cancelsBase = tileCancels.count
    expect(slowTiles.runningCount == 3 && rasterStarts.count == 1 && leaving.isRendering && leaving.isActive,
           "tile and raster renders are in flight on the results screen (tiles \(slowTiles.runningCount), raster \(rasterStarts.count))")
    leaving.setActive(false)   // the user leaves the results screen
    for _ in 0..<400 where tileCancels.count < cancelsBase + 3 || rasterCancels.count < 1 { try await Task.sleep(for: .milliseconds(10)) }
    expect(tileCancels.count == cancelsBase + 3 && rasterCancels.count == 1 && slowTiles.isIdle && !leaving.isRendering && !leaving.isActive && !leavingScene.hasFarRasters && leavingScene.tiles.count == 0,
           "leaving the results screen cancels every tile render (\(tileCancels.count - cancelsBase)) and the raster render (\(rasterCancels.count)); nothing is installed")
    leaving.setCamera(MapCamera(center: leaving.camera.center, scale: 1 / 40))   // zooming while away starts nothing
    leaving.displayScale = 2
    try await Task.sleep(for: .milliseconds(200))
    expect(tileStarts.count == startsBase && rasterStarts.count == 1 && slowTiles.isIdle && !leaving.isRendering, "nothing is rendered while the results screen is away")
    leaving.setActive(true)
    for _ in 0..<400 where tileStarts.count < startsBase + 3 || rasterStarts.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    expect(tileStarts.count >= startsBase + 3 && rasterStarts.count == 2 && leaving.isRendering, "coming back renders the view again (tiles +\(tileStarts.count - startsBase), raster \(rasterStarts.count))")
    // A scene that finishes loading while the results screen is away starts nothing; coming back starts the tiles and the raster.
    let lateTileStarts = CountBox(), lateRasterStarts = CountBox()
    let lateTiles = RoadTileScheduler(maxConcurrent: 3) { _, _ in
        lateTileStarts.increment()
        for _ in 0..<5_000 { if Task.isCancelled { return nil }; try? await Task.sleep(for: .milliseconds(2)) }
        return nil
    }
    let late = ResultsBrowserModel(cache: cache, rasterRenderer: { _, _, _ in
        lateRasterStarts.increment()
        for _ in 0..<5_000 { if Task.isCancelled { return [] }; try? await Task.sleep(for: .milliseconds(2)) }
        return []
    }, tileScheduler: lateTiles)
    late.viewSize = CGSize(width: 773, height: 418)
    late.show(results)
    late.setActive(false)   // the user leaves before the scene has loaded
    for _ in 0..<400 where late.scene == nil { try await Task.sleep(for: .milliseconds(25)) }
    guard let lateScene = late.scene, let lateLayers = late.layers else { fail("the scene must load while inactive") }
    late.setCamera(MapCamera(center: CGPoint(x: lateLayers.bounds.midX, y: lateLayers.bounds.midY), scale: 1 / 25))
    try await Task.sleep(for: .milliseconds(300))
    expect(!late.isActive && lateTileStarts.count == 0 && lateRasterStarts.count == 0 && lateTiles.isIdle && !late.isRendering && !lateScene.hasFarRasters,
           "a scene that loads while the screen is away starts no render (tiles \(lateTileStarts.count), raster \(lateRasterStarts.count))")
    late.setActive(true)
    for _ in 0..<400 where lateTileStarts.count < 3 || lateRasterStarts.count < 1 { try await Task.sleep(for: .milliseconds(10)) }
    expect(lateTiles.runningCount == 3 && lateRasterStarts.count == 1 && late.isRendering, "coming back starts the tiles of the view and the raster render (tiles \(lateTileStarts.count), raster \(lateRasterStarts.count))")
    late.clear()

    // Replacing the scene (new results shown) cancels both again.
    let cancelsBefore = (tileCancels.count, rasterCancels.count)
    leaving.show(results)
    for _ in 0..<400 where tileCancels.count < cancelsBefore.0 + 3 || rasterCancels.count < cancelsBefore.1 + 1 { try await Task.sleep(for: .milliseconds(10)) }
    expect(tileCancels.count >= cancelsBefore.0 + 3 && rasterCancels.count == cancelsBefore.1 + 1, "showing other results cancels the tile and raster renders of the replaced scene (tiles +\(tileCancels.count - cancelsBefore.0), raster +\(rasterCancels.count - cancelsBefore.1))")
    leaving.clear()
    for _ in 0..<200 where leaving.isRendering { try await Task.sleep(for: .milliseconds(10)) }
    expect(!leaving.isRendering && slowTiles.isIdle, "clearing the browser cancels everything")
    print("PASS results browser: scene loading, route layers in the map plane, fit/zoom/pan, selection swap, scene reuse, failed scene, stale failure, rasters")
}

// MARK: - Map coverage regression (the "large parts of the road network are not drawn" bug)

/// For several zooms and positions, every square of a 16x16 split of the map view that has edges in the reference (every edge, full
/// geometry, no level of detail, no thinning, no raster) must have roads on the map (vector polylines of the plan or raster pixels).
/// The only tolerance is the intended thinning of the coverage fill: it draws at least two evenly spaced edges per 1.5 km cell, and an
/// edge belongs to a cell by its bounding box, so a square whose only roads are edges the fill did not pick can stay empty: at most 4 % of
/// the squares with roads per view (and at least 3 squares), 1.5 % over all views. With a tier rule alone 51 % / 72 % / 72 % of these squares
/// are empty for Istanbul / Ankara / Kirklareli.
@MainActor
private func index(of scene: ProvinceMapScene) -> RoadMapIndex { scene.index }

@MainActor
private func testMapCoverage(routingDirectory: URL, quick: Bool) async throws {
    let cache = ProvinceCache(directory: routingDirectory)
    let size = CGSize(width: 773, height: 418)
    let provinces = quick ? [("TR-39", "Kırklareli")] : [("TR-39", "Kırklareli"), ("TR-06", "Ankara"), ("TR-34", "İstanbul")]
    var summary: [String] = []
    let tiler = RoadTileScheduler(maxConcurrent: max(2, ProcessInfo.processInfo.activeProcessorCount))
    for (code, name) in provinces {
        let province = try await cache.province(for: code)
        let scene = ProvinceMapScene(province: province)
        let rasters = await RoadFarRaster.renderLevels(index: scene.index, bounds: scene.bounds)
        scene.setFarRasters(rasters)
        expect(!rasters.isEmpty, "\(name): far rasters rendered")
        let reference = ReferenceEdges(graph: province.graph, plane: scene.plane)
        expect(reference.edgeCount == province.graph.edgeCount + province.graph.displayLayerCount, "\(name): reference holds every edge and every display-layer polyline")
        let bounds = scene.bounds
        var referenceCells = 0, missingCells = 0, views = 0
        var reference64 = 0, missing64 = 0
        var zoomsSeen = Set<String>()
        for zoom in [nil, 400, 200, 100, 75, 50, 25, 12, 3] as [Double?] {
            let scale = zoom.map { CGFloat(1 / $0) } ?? MapCamera.fitting(bounds, in: size, padding: 24).scale
            let halfWidth = size.width / 2 / scale, halfHeight = size.height / 2 / scale
            var centers = [CGPoint(x: bounds.midX, y: bounds.midY)]
            if zoom != nil && halfWidth * 2 < bounds.width * 1.2 {
                centers += [CGPoint(x: bounds.minX + halfWidth, y: bounds.minY + halfHeight), CGPoint(x: bounds.maxX - halfWidth, y: bounds.minY + halfHeight),
                            CGPoint(x: bounds.minX + halfWidth, y: bounds.maxY - halfHeight), CGPoint(x: bounds.maxX - halfWidth, y: bounds.maxY - halfHeight)]
            }
            for center in centers {
                let camera = MapCamera(center: center, scale: scale)
                let wanted = reference.coverage(camera: camera, size: size)
                guard wanted.coveredCount > 0 else { continue }
                await renderTiles(tiler, scene: scene, camera: camera, size: size)   // the app state "tiles ready" (5 up to 100 m/px)
                let layer = MapRoadLayer.make(scene: scene, camera: camera, size: size)
                let missing = RoadCoverage.drawn(layer: layer, scene: scene, camera: camera, size: size).missing(comparedTo: wanted).count
                let allowed = max(3, Int((0.04 * Double(wanted.coveredCount)).rounded(.up)))
                expect(missing <= allowed, "\(name) \(zoom.map { "\(Int($0)) m/px" } ?? "fit") at (\(Int(center.x)), \(Int(center.y))): \(missing) of \(wanted.coveredCount) squares with roads are empty (allowed \(allowed))")
                referenceCells += wanted.coveredCount; missingCells += missing; views += 1
                // The same on a 64x64 split (12x6.5 px squares): a coarse grid counts a square as drawn with a single dash.
                let wanted64 = reference.coverage(camera: camera, size: size, cells: 64)
                reference64 += wanted64.coveredCount
                missing64 += RoadCoverage.drawn(layer: layer, scene: scene, camera: camera, size: size, cells: 64).missing(comparedTo: wanted64).count
                zoomsSeen.insert(zoom.map { String(Int($0)) } ?? "fit")
                // 100 m/px and coarser: the province raster, never coarser than 1.7x the view; 5 up to 100 m/px: every tile of the view is ready; below: vector.
                let mpp = Double(camera.metersPerPixel)
                if let raster = layer.raster {
                    expect(raster.metersPerPixel <= mpp * 1.7 + 1e-9 && mpp >= RoadFarRaster.minimumMetersPerPixel, "\(name): raster level \(Int(raster.metersPerPixel)) at \(Int(mpp)) m/px")
                } else if mpp >= RoadTiles.minimumMetersPerPixel && mpp < RoadTiles.maximumMetersPerPixel {
                    expect(layer.usesTiles && layer.pendingTileRects.isEmpty && !layer.tiles.isEmpty && layer.vectorDraws.isEmpty, "\(name): \(Int(mpp)) m/px is drawn by tiles that are all ready")
                } else {
                    expect(mpp < RoadTiles.minimumMetersPerPixel || scene.farRaster(forMetersPerPixel: mpp) == nil, "\(name): vector map only where no tile or raster applies")
                }
            }
        }
        expect(views >= 12 && zoomsSeen.count >= 8, "\(name): the check must see many views (\(views) views, \(zoomsSeen.count) zooms)")
        expect(Double(missingCells) <= 0.015 * Double(referenceCells), "\(name): \(missingCells) of \(referenceCells) squares empty over all views")
        expect(Double(missing64) <= 0.10 * Double(reference64), "\(name): \(missing64) of \(reference64) squares empty on the 64x64 grid (allowed 10 %)")
        print("INFO \(name): 64x64 grid \(missing64) of \(reference64) squares with roads empty (\(String(format: "%.1f", 100 * Double(missing64) / Double(reference64))) %)")
        // Dense districts: the densest 1.5 km cells (the most edges) must be visibly inked on every raster level, much more than with
        // a major-roads-only raster (the control that shows the measure discriminates).
        let dense = index(of: scene).fineCellCounts().map { (rect: $0.rect, edges: $0.perTier.reduce(0, +)) }.sorted { $0.edges > $1.edges }.prefix(name == "Kırklareli" ? 40 : 100)
        for raster in scene.debugFarRasters {
            let inked = dense.map { raster.inkShare(in: $0.rect) }.reduce(0, +) / Double(dense.count)
            let control = RoadFarRaster.render(index: scene.index, bounds: scene.bounds, metersPerPixel: raster.metersPerPixel, tiers: [.major], includeFill: false)
            let controlInk = control.map { c in dense.map { c.inkShare(in: $0.rect) }.reduce(0, +) / Double(dense.count) } ?? 0
            print("INFO \(name) dense cells (top \(dense.count), up to \(dense.first?.edges ?? 0) edges) at \(Int(raster.metersPerPixel)) m/px: mean ink \(String(format: "%.2f", inked)), major-only raster \(String(format: "%.2f", controlInk))")
            // Measured values (the INFO lines above): Istanbul 0.75/0.86/0.94, Ankara 0.68/0.79/0.90 at 100/200/400 m/px; Kirklareli
            // (villages only) 0.24/0.32/0.46/0.67 at 50/100/200/400. Floors sit a little below those, and the new raster must beat the control.
            let floors: [Double: Double] = name == "Kırklareli" ? [100: 0.25, 200: 0.38, 400: 0.55] : [100: 0.60, 200: 0.72, 400: 0.85]
            expect(inked >= (floors[raster.metersPerPixel] ?? 0.5) && inked >= controlInk + 0.05,
                   "\(name): the densest cells are inked at \(Int(raster.metersPerPixel)) m/px (mean \(String(format: "%.2f", inked)), old raster \(String(format: "%.2f", controlInk)))")
        }
        // Raster selection: the coarsest level not coarser than the view, or the finest level when it is at most 1.7x coarser.
        let levels = rasters.map(\.metersPerPixel).sorted()
        expect(scene.farRaster(forMetersPerPixel: 99) == nil && scene.farRaster(forMetersPerPixel: 5_000)?.metersPerPixel == levels.last, "\(name): raster selection at the ends")
        expect(scene.farRaster(forMetersPerPixel: 100)?.metersPerPixel == 100 && scene.farRaster(forMetersPerPixel: 250)?.metersPerPixel == 200, "\(name): 100 and 250 m/px use the 100 and 200 m rasters")
        expect(rasters.allSatisfy { $0.image.bitsPerPixel == 8 && $0.image.isMask }, "\(name): the province rasters are 8-bit alpha masks")

        // Dense city cores (the bounding-box centre and corners above are rural or at sea): views at 6 up to 75 m/px (`DenseCoreViews.zooms`) around
        // the cores of the province. At 5 up to 100 m/px (tiles ready) at most 5 % of the 64x64 squares with roads may be empty in every
        // view; in the vector range (2 and 4 m/px) nothing may be empty: every tier is drawn in full, unthinned.
        let cores = quick ? [DenseCoreViews.kirklareli] : DenseCoreViews.istanbulAnkara.filter { $0.provinceCode == code }
        for core in cores {
            let center = scene.plane.point(GeoPoint(latitude: core.latitude, longitude: core.longitude))
            for zoom in DenseCoreViews.vectorZooms + DenseCoreViews.zooms {
                let camera = MapCamera(center: center, scale: CGFloat(1 / zoom))
                await renderTiles(tiler, scene: scene, camera: camera, size: size)
                let layer = MapRoadLayer.make(scene: scene, camera: camera, size: size)
                var line = "INFO dense core \(core.name) \(Int(zoom)) m/px:"
                var share64 = 0.0
                for cells in [16, 64, 128] {
                    let wanted = reference.coverage(camera: camera, size: size, cells: cells)
                    guard wanted.coveredCount > 0 else { fail("\(core.name) at \(Int(zoom)) m/px: the view holds no roads (wrong coordinates?)") }
                    let missing = RoadCoverage.drawn(layer: layer, scene: scene, camera: camera, size: size, cells: cells).missing(comparedTo: wanted).count
                    let share = Double(missing) / Double(wanted.coveredCount)
                    if cells == 64 { share64 = share }
                    line += String(format: " %dx%d %d/%d = %.1f %%;", cells, cells, missing, wanted.coveredCount, share * 100)
                }
                let tiled = zoom >= RoadTiles.minimumMetersPerPixel && zoom < RoadTiles.maximumMetersPerPixel
                print(line + (tiled ? " (tiles)" : " (vector)"))
                if tiled {
                    expect(layer.usesTiles && layer.pendingTileRects.isEmpty && layer.vectorDraws.isEmpty, "\(core.name) \(Int(zoom)) m/px: all tiles of the view are ready")
                    expect(share64 <= 0.05, "\(core.name) at \(Int(zoom)) m/px: \(String(format: "%.1f", share64 * 100)) % of the 64x64 squares with roads are empty (allowed 5 %)")
                } else {
                    expect(!layer.usesTiles && layer.raster == nil && share64 == 0, "\(core.name) at \(Int(zoom)) m/px: the vector map leaves no square with roads empty (\(String(format: "%.1f", share64 * 100)) %)")
                }
            }
        }
        summary.append("\(name) \(missingCells)/\(referenceCells) in \(views) views")
    }

    // Coverage fill: only edges of tiers that are not shown, at most the target per cell, none when the shown tiers already suffice.
    let province = try await cache.province(for: "TR-39")
    let index = ProvinceMapScene(province: province).index
    let wholeProvince = index.plan(visible: CGRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6), metersPerPixel: 100, fill: true)
    let noFill = index.plan(visible: CGRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6), metersPerPixel: 100, fill: false)
    let fills = wholeProvince.draws.filter(\.isFill)
    expect(!fills.isEmpty && noFill.draws.allSatisfy { !$0.isFill } && noFill.draws.count == wholeProvince.draws.count - fills.count, "the fill adds draws and can be switched off")
    expect(fills.allSatisfy { !wholeProvince.shownTiers.contains($0.tier) && !$0.cell.coarse && $0.stride >= 1 }, "fill draws are fine cells of tiers that are not shown")
    var perCell: [RoadCellID: Int] = [:]
    for draw in fills { perCell[draw.cell, default: 0] += (draw.edgeCount + draw.stride - 1) / draw.stride }
    expect(perCell.values.allSatisfy { $0 <= RoadMapIndex.fillTarget(metersPerPixel: 100) }, "a cell is filled up to the target at most")
    // The fill rule exactly: with no thinning, a fine cell has fill draws iff it shows fewer edges than the target and has hidden-tier edges.
    let unlimited = [Int.max, Int.max, Int.max, Int.max]
    let fillPlan = index.plan(visible: CGRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6), metersPerPixel: 100, budget: unlimited, fill: true)
    let filledCells = Set(fillPlan.draws.filter(\.isFill).map(\.cell))
    let target = RoadMapIndex.fillTarget(metersPerPixel: 100)
    var rule = (withFill: 0, without: 0)
    for entry in index.fineCellCounts() {
        let shown = fillPlan.shownTiers.reduce(0) { $0 + entry.perTier[$1.rawValue] }
        let hidden = RoadTier.allCases.filter { !fillPlan.shownTiers.contains($0) }.reduce(0) { $0 + entry.perTier[$1.rawValue] }
        let expected = shown < target && hidden > 0
        expect(filledCells.contains(entry.cell) == expected, "fine cell \(entry.cell.column),\(entry.cell.row): shown \(shown), hidden \(hidden), target \(target) -> fill \(expected)")
        if expected { rule.withFill += 1 } else { rule.without += 1 }
    }
    expect(rule.withFill > 0 && rule.without > 0, "the fill rule is exercised both ways (\(rule.withFill) cells with fill, \(rule.without) without)")
    let overridden = index.plan(visible: CGRect(x: -1e6, y: -1e6, width: 2e6, height: 2e6), metersPerPixel: 100, tiers: [.major], fill: true)
    expect(overridden.shownTiers == [.major] && overridden.draws.contains { $0.tier == .secondary && $0.isFill }, "a tier override makes the left-out tiers part of the fill")
    print("PASS map coverage regression (16x16: every square with roads has roads on the map, per view <= 4 %, overall <= 1.5 %; 64x64 <= 10 %; densest cells inked on every raster level): \(summary.joined(separator: "; "))")
}

// MARK: - Write mode

@MainActor
private func testTextModel() {
    let model = TextModel()
    expect(model.validation == .empty && model.size == nil && model.problem == nil && model.preview == nil && model.routeKmRange == nil,
           "a new text model is empty")
    model.text = "   "
    expect(model.validation == .empty && model.problem == nil, "only spaces is empty, not an error")
    model.text = "ankara"
    guard let ankara = model.textShape, let size = model.size else { fail("ankara must be valid") }
    expect(model.text == "ankara" && ankara.path.text == "ANKARA", "the field keeps what was typed; the path is uppercased")
    expect(model.usesDefaultSize && near(size.letterHeightMeters, 500, 1e-6)
           && near(size.totalKm, ankara.totalKm(letterHeightMeters: 500), 1e-9), "default: 500 m letters, the length follows")
    guard let range = model.routeKmRange else { fail("ANKARA has a size range") }
    expect(range.upperBound == 30 && range.lowerBound >= ankara.minimumRouteKm && range.lowerBound - ankara.minimumRouteKm < 0.5,
           "the range starts at the first half kilometre with legible letters: \(range)")
    model.setRouteKm(15.2)
    expect(model.chosenRouteKm == 15 && model.size?.totalKm == 15 && !model.usesDefaultSize, "0.5 km steps")
    model.setRouteKm(2)
    expect(model.chosenRouteKm == range.lowerBound, "clamped to the shortest legible route")
    model.setRouteKm(99)
    expect(model.chosenRouteKm == 30, "clamped to 30 km")
    model.setRouteKm(.nan)
    expect(model.chosenRouteKm == 30, "a non-finite value is ignored")

    // A chosen length is kept across text changes and clamped to what the current text allows.
    model.setRouteKm(11)
    model.text = "İSTANBUL"
    expect(model.chosenRouteKm == 11 && model.size?.totalKm == model.textShape?.minimumRouteKm, "a longer word needs more: clamped")
    model.text = "ankara"
    expect(model.size?.totalKm == 11, "and the choice comes back")
    model.useDefaultSize()
    expect(model.usesDefaultSize && near(model.size?.letterHeightMeters ?? 0, 500, 1e-6), "back to 500 m letters")

    // Defaults outside the 1-30 km limit.
    model.text = "ĞĞĞĞĞĞĞĞĞĞ"
    expect(model.size?.totalKm == 30 && (model.size?.letterHeightMeters ?? 0) < 500 && (model.size?.letterHeightMeters ?? 0) >= 400,
           "500 m would exceed 30 km: 30 km with smaller letters")
    model.text = "1"
    expect(model.size?.totalKm == 1 && (model.size?.letterHeightMeters ?? 0) > 500, "500 m would be below 1 km: 1 km with larger letters")

    // Errors and the character count.
    model.text = "  a   b "
    expect(model.characterCount == 3, "outer spaces dropped, runs counted once")
    model.text = "AB?ß?"
    expect(model.validation == .invalid(.unsupportedCharacters(["?", "ß"])) && model.size == nil && model.preview == nil
           && model.problem == UIMessage("error.text.unsupported", arguments: [.text("? ß")]), "unsupported characters are listed")
    model.text = "ABCDEFGHIJK"
    expect(model.characterCount == 11 && model.problem == UIMessage("error.text.tooLong", arguments: [.count(11), .count(10)]),
           "the 10-character limit")

    // Preview geometry: y down, from the top left; connectors once each; markers at the path's ends.
    model.text = "Lİ"
    guard let preview = model.preview, let path = model.textShape?.path else { fail("Lİ has a preview") }
    expect(preview.width == path.segments.flatMap { [$0.from.x, $0.to.x] }.max()! && preview.height == 8, "bounds in grid units")
    expect(preview.start == pt(0, 2), "L starts at its top: two units below the dot's top")
    expect(preview.connectors.count == path.segments.filter { $0.kind == .connector && !$0.isRepeat }.count, "each connector once")
    let points = preview.strokes.flatMap { $0 } + preview.connectors.flatMap { $0 } + [preview.start, preview.end]
    expect(points.allSatisfy { $0.x >= 0 && $0.x <= preview.width && $0.y >= 0 && $0.y <= preview.height }, "inside the bounds")
    expect(preview.strokes.allSatisfy { $0.count >= 2 }, "strokes are polylines")

    // Clearing is one undo step that restores text and size; only undo/redo report back.
    let manager = UndoManager()
    manager.groupsByEvent = false
    model.attach(undoManager: manager)
    var applied = 0
    model.onHistoryApplied = { applied += 1 }
    model.text = "ankara"
    model.setRouteKm(14)
    expect(!manager.canUndo, "typing and sizing register nothing (the field undoes typing itself)")
    model.clear()
    expect(model.text.isEmpty && model.chosenRouteKm == nil && manager.canUndo && applied == 0, "clear empties and is undoable")
    expect(manager.undoActionName == "write.action.clear", "the action has a name: \(manager.undoActionName)")
    manager.undo()
    expect(model.text == "ankara" && model.size?.totalKm == 14 && applied == 1 && manager.canRedo, "undo restores text and size")
    manager.redo()
    expect(model.text.isEmpty && applied == 2, "redo clears again")
    model.clear()
    manager.undo()
    expect(model.text == "ankara", "clearing an empty text registers nothing")
    print("PASS write mode model: validation, default 500 m size, size range and clamping, preview geometry, undoable clear")
}

@MainActor
private func testWriteMode(routingDirectory: URL) async {
    let suite = "ogpx.tests.write.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { fail("cannot create a test UserDefaults suite") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(directory: routingDirectory, defaults: defaults)
    await model.loadData()
    let manager = UndoManager()
    manager.groupsByEvent = false
    model.drawing.attach(undoManager: manager)
    model.writing.attach(undoManager: manager)
    model.selection.select("TR-39")
    model.next()

    expect(model.inputMode == .draw, "Draw is the default mode")
    model.drawing.applyTemplate(.heart)
    model.inputMode = .write
    expect(!model.canFindRoutes && model.currentRequest == nil, "Write mode searches the text, not the hidden drawing")
    model.writing.text = "l"
    guard let request = model.currentRequest, let text = request.text else { fail("a text gives a request") }
    expect(request.shape == text.shape.shape && request.sizing.mode == .routeLength && request.strokes.isEmpty, "the text is the shape")
    let base = ShapeMatcher()
    expect(MatchExecutor.matcher(for: request, base: base).config == base.config.forText, "a text is searched with the text settings")
    expect(MatchExecutor.rankingPenalty(for: request) != nil, "a text is ranked legibility-aware")
    expect(request.sizing.targetKm == model.writing.size?.totalKm && near(text.letterHeightMeters, model.writing.size!.letterHeightMeters),
           "the size of the text, not the drawing's \(model.sizeKm) km")
    model.inputMode = .draw
    expect(model.currentRequest?.text == nil && model.drawing.template == .heart, "the drawing is still there")
    model.inputMode = .write
    expect(model.writing.text == "l", "and so is the text")

    // ⌘N clears the current mode only; undo and redo show the mode they changed.
    model.newDrawing()
    expect(model.writing.text.isEmpty && model.drawing.template == .heart && model.inputMode == .write && model.step == .draw,
           "New in Write mode clears the text")
    manager.undo()
    expect(model.writing.text == "l" && model.inputMode == .write, "undo brings it back")
    manager.undo()
    expect(model.drawing.template == nil && model.inputMode == .draw && model.writing.text == "l",
           "undoing a drawing step from Write mode shows Draw mode")
    manager.redo()
    expect(model.drawing.template == .heart && model.inputMode == .draw, "redo stays there")
    manager.redo()
    expect(model.writing.text.isEmpty && model.inputMode == .write, "redoing the text clear shows Write mode")
    manager.undo()
    expect(model.writing.text == "l", "restored")

    // A real search: results carry the requested length and one legibility value per letter.
    model.writing.text = "LT"
    model.writing.useDefaultSize()
    guard let searched = model.currentRequest else { fail("LT gives a request") }
    model.findRoutes()
    expect(model.step == .results, "find routes works unchanged")
    await model.run.waitForCompletion()
    guard let results = model.run.results, !results.items.isEmpty else { fail("LT in Kırklareli must give routes: \(model.run.state)") }
    guard let graph = try? BundledProvincePackStore(directory: routingDirectory).loadGraph(for: "TR-39"),
          let searchedText = searched.text,
          let direct = try? await ShapeMatcher(config: ShapeMatchConfig().forText)
            .match(shape: searched.shape, province: ShapeMatchProvince(graph: graph), profile: searched.activity.profile,
                   size: searched.sizing,
                   rankingPenalty: TextLegibility.defaultRankingPenalty(for: searchedText.shape,
                                                                         letterHeightMeters: searchedText.letterHeightMeters))
    else { fail("direct text match") }
    expect(results.items.map(\.matchedRoute) == direct.routes.map(\.route.points),
           "the app's text search is the matcher with the text settings and the legibility-aware order")
    expect(results.items.map(\.rank) == Array(1...results.items.count),
           "the results keep the matcher's order even where a lower-ranked route has the higher score")
    expect(results.items.allSatisfy(\.isText), "text results are marked as text")
    expect(results.items.map(\.routeEdges) == direct.routes.map(\.route.edges)
           && results.items.map(\.routingLengthMeters) == direct.routes.map(\.route.lengthMeters)
           && results.items.map(\.score) == direct.routes.map(\.score),
           "the display geometry changes only what is drawn: same edges, same routing lengths, same scores as the matcher")
    for item in results.items {
        var rebuilt: [GeoPoint] = []
        for (position, edge) in item.routeEdges.enumerated() { graph.appendDisplayGeometry(ofEdge: edge.edgeID, forward: edge.forward, skipFirst: position > 0, to: &rebuilt) }
        expect(item.route == rebuilt, "a text route is the display geometry of its edges, joints not repeated")
    }
    for item in results.items {
        expect(item.requestedKm == searched.sizing.targetKm, "requested length on every result")
        expect(item.letters.map(\.character) == ["L", "T"] && item.letters.allSatisfy { $0.meanDeviationRatio.isFinite && $0.hausdorffRatio > 0 },
               "one value per letter")
        expect(item.flaggedLetters == item.letters.filter(\.exceedsLimits), "the flagged letters are those beyond the limits")
    }
    model.back()
    expect(model.step == .draw && model.canGo(to: .results), "results belong to the current text")
    model.writing.text = "LL"
    expect(!model.canGo(to: .results), "another text needs a new search")
    model.inputMode = .draw
    expect(!model.canGo(to: .results), "the drawing is another request")

    let drawn = model.currentRequest
    if let drawn {
        expect(MatchExecutor.matcher(for: drawn, base: base).config == base.config, "a drawing keeps the matcher unchanged")
        expect(MatchExecutor.rankingPenalty(for: drawn) == nil, "the app adds no ranking penalty to a drawing")
    }
    model.findRoutes()
    await model.run.waitForCompletion()
    expect(model.run.results?.request == drawn && model.run.results?.items.allSatisfy { !$0.isText && $0.letters.isEmpty } == true,
           "drawing results carry no letters")
    expect(model.run.results?.items.allSatisfy { $0.requestedKm == drawn?.sizing.targetKm } == true,
           "drawing results show the requested length too")
    expect(TextRouteEstimate.routedKm(requestedKm: 10, profile: .foot) == 10 * TextRouteEstimate.factor(for: .foot)
           && TextRouteEstimate.factor(for: .foot) > 1 && TextRouteEstimate.factor(for: .bicycle) > 1, "estimates are longer than requested")
    print("PASS write mode app flow: mode keeps content, New and undo act on the right mode, search gives requested length and per-letter values")
}
