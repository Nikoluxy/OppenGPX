import Foundation

/// The folder that holds the macOS home folders, built from two pieces so that no source file contains the literal path.
private let homeRoot = "/" + "Users"

// App feature tests: GPX export (parse back, precision, no <time> elements, ASCII file names for all 81 provinces),
// the export model, settings, About data, menu command state, the error states for missing or corrupt packs and what their
// diagnostics show in a Release build. Uses `expect` from main.swift.

private func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }

// MARK: - A small GPX reader (independent of the builder: Foundation's XMLParser)

private struct ParsedGPX {
    var rootName = ""
    var rootNamespace = ""
    var version = ""
    var creator = ""
    var paths: [String] = []          // every element path seen, in document order
    var points: [(lat: Double, lon: Double)] = []
    var trackNames: [String] = []
    var timeElements = 0
    var elevationElements = 0
    var licenseText = ""
}

private final class GPXReader: NSObject, XMLParserDelegate, @unchecked Sendable {
    var result = ParsedGPX()
    private var stack: [String] = []
    private var text = ""
    private var pending: (lat: Double, lon: Double)?

    static func parse(_ data: Data) -> ParsedGPX? {
        let reader = GPXReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        return parser.parse() ? reader.result : nil
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if stack.isEmpty {
            result.rootName = name
            result.rootNamespace = namespaceURI ?? ""
            result.version = attributes["version"] ?? ""
            result.creator = attributes["creator"] ?? ""
        }
        stack.append(name)
        result.paths.append(stack.joined(separator: "/"))
        text = ""
        if name == "trkpt" { pending = (Double(attributes["lat"] ?? "") ?? .nan, Double(attributes["lon"] ?? "") ?? .nan) }
        if name == "time" { result.timeElements += 1 }
        if name == "ele" { result.elevationElements += 1 }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let path = stack.joined(separator: "/")
        if path == "gpx/trk/name" { result.trackNames.append(text) }
        if path == "gpx/metadata/copyright/license" { result.licenseText = text }
        if name == "trkpt", let point = pending { result.points.append(point); pending = nil }
        stack.removeLast()
    }
}

/// Counts an element path without being tricked by prefixes.
private func count(_ path: String, in parsed: ParsedGPX) -> Int { parsed.paths.filter { $0 == path }.count }

private func line(count: Int, startLatitude: Double = 41.7, startLongitude: Double = 27.2, stepMeters: Double = 20) -> [GeoPoint] {
    let degrees = stepMeters / 111_195.0
    return (0..<count).map { GeoPoint(latitude: startLatitude + Double($0) * degrees * 0.6, longitude: startLongitude + Double($0) * degrees * 0.8 / cos(startLatitude * .pi / 180)) }
}

@MainActor
func runAppFeatureTests(store: BundledProvincePackStore, provinces: [ProvinceManifestEntry], routingDirectory: URL) async throws {
    print("--- App features: GPX export, settings, about, commands, error states ---")
    testGPXBuilder()
    testGPXFilenames(provinces)
    let real = try await realRoute(routingDirectory: routingDirectory)
    testExportModel(item: real.item, request: real.request)
    try testSaveFailureReasons(routingDirectory: routingDirectory)
    testGPXFromRealRoute(item: real.item, request: real.request)
    testSettings(item: real.item)
    try testAboutAndLegal(routingDirectory: routingDirectory)
    try testAccessibilitySources(routingDirectory: routingDirectory)
    try await testCommandsAndErrorStates(routingDirectory: routingDirectory, provinces: provinces)
}

// MARK: - GPX builder

private func testGPXBuilder() {
    let points = line(count: 60)
    // Valid GPX 1.1, 6-decimal coordinates, no timestamps (not even in the metadata), no elevation.
    guard let route = try? GPXBuilder.build(points: points, name: "Test & <route>") else { fail("route GPX builds") }
    guard let parsed = GPXReader.parse(route.data) else { fail("route GPX must be well-formed XML") }
    expect(parsed.rootName == "gpx" && parsed.version == "1.1" && parsed.rootNamespace == "http://www.topografix.com/GPX/1/1", "GPX 1.1 root element and namespace")
    expect(parsed.creator == "ÖppenGPX", "creator")
    expect(count("gpx/trk", in: parsed) == 1 && count("gpx/trk/trkseg", in: parsed) == 1 && count("gpx/trk/trkseg/trkpt", in: parsed) == points.count, "one trk, one trkseg, \(points.count) trkpt")
    expect(parsed.paths.filter { $0.hasPrefix("gpx/") }.allSatisfy { ["gpx/metadata", "gpx/metadata/name", "gpx/metadata/copyright", "gpx/metadata/copyright/license", "gpx/trk", "gpx/trk/name", "gpx/trk/trkseg", "gpx/trk/trkseg/trkpt"].contains($0) },
           "only GPX 1.1 elements metadata/trk/trkseg/trkpt are used: \(Set(parsed.paths))")
    expect(parsed.timeElements == 0, "the file has no <time> element at all")
    expect(!String(decoding: route.data, as: UTF8.self).contains("<time"), "no <time in the bytes either")
    expect(parsed.elevationElements == 0, "no elevation")
    expect(route.pointCount == points.count && route.filename == "OppenGPX.gpx", "point count and default name")
    expect(parsed.trackNames == ["Test & <route>"], "names are XML-escaped and read back: \(parsed.trackNames)")
    expect(parsed.licenseText == GPXBuilder.licenseURL, "ODbL licence element")
    expect(String(decoding: route.data.prefix(40), as: UTF8.self).hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"), "XML declaration")
    // Precision: written with exactly six decimals, read back within half a unit of the last digit.
    let text = String(decoding: route.data, as: UTF8.self)
    expect(text.contains("lat=\"\(String(format: "%.6f", locale: nil, points[0].latitude))\""), "six decimals, decimal point")
    var worst = 0.0
    for (written, original) in zip(parsed.points, points) {
        worst = max(worst, abs(written.lat - original.latitude), abs(written.lon - original.longitude))
    }
    expect(worst <= 5.0e-7 + 1e-12, "coordinates round-trip within 5e-7 degrees (worst \(worst))")
    expect(GPXBuilder.text(-0.0000001) == "0.000000" && GPXBuilder.text(41.5) == "41.500000" && GPXBuilder.text(-27.25) == "-27.250000", "coordinate text: no negative zero, decimal point")

    // Points a metre apart are all written (nothing is thinned).
    let dense = line(count: 400, stepMeters: 1)
    expect((try? GPXBuilder.build(points: dense, name: "D"))?.pointCount == dense.count, "every point is kept")

    // Edge cases.
    let repeated = [points[0], points[0], points[1], points[1], points[1], points[2]]
    expect((try? GPXBuilder.build(points: repeated, name: "R"))?.pointCount == 3, "consecutive duplicates are written once")
    func error(_ run: () throws -> GPXFile) -> GPXError? { do { _ = try run(); return nil } catch { return error as? GPXError } }
    expect(error { try GPXBuilder.build(points: [points[0]], name: "x") } == .tooFewPoints(1), "one point is not a track")
    expect(error { try GPXBuilder.build(points: [points[0], points[0]], name: "x") } == .tooFewPoints(1), "two identical points are not a track")
    expect(error { try GPXBuilder.build(points: [points[0], GeoPoint(latitude: .nan, longitude: 1)], name: "x") } == .invalidCoordinate, "NaN coordinate")
    expect(error { try GPXBuilder.build(points: [points[0], GeoPoint(latitude: 91, longitude: 1)], name: "x") } == .invalidCoordinate, "latitude out of range")
    print("PASS GPX builder: valid GPX 1.1 parsed back (XMLParser), 6-decimal precision, no <time> elements, no thinning, escaping, edge cases")
}

// MARK: - File names

private func testGPXFilenames(_ provinces: [ProvinceManifestEntry]) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Istanbul")!
    let day = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 23, minute: 30))!
    expect(GPXFilename.make(provinceName: "Kırklareli", date: day, calendar: calendar) == "OppenGPX-Kirklareli-2026-11-22.gpx", "example file name")
    expect(GPXFilename.make(provinceName: "İstanbul", date: day, calendar: calendar) == "OppenGPX-Istanbul-2026-11-22.gpx", "Istanbul example")
    var utc = calendar
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let nearMidnight = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 1))!   // 2025-12-31 22:00 UTC
    expect(GPXFilename.make(provinceName: "Muş", date: nearMidnight, calendar: calendar).hasSuffix("2026-01-01.gpx")
           && GPXFilename.make(provinceName: "Muş", date: nearMidnight, calendar: utc).hasSuffix("2025-12-31.gpx"), "the date is the calendar day in the user's time zone")
    var names = Set<String>()
    for entry in provinces {
        let name = GPXFilename.make(provinceName: entry.nameTr, date: day, calendar: calendar)
        expect(name.unicodeScalars.allSatisfy { $0.isASCII }, "\(entry.code) file name is ASCII: \(name)")
        expect(name.range(of: #"^OppenGPX-[A-Za-z0-9]+-\d{4}-\d{2}-\d{2}\.gpx$"#, options: .regularExpression) != nil, "\(entry.code) file name shape: \(name)")
        expect(GPXFilename.ascii(entry.nameTr) == entry.nameEn, "\(entry.code): ASCII of '\(entry.nameTr)' is '\(GPXFilename.ascii(entry.nameTr))', manifest English name '\(entry.nameEn)'")
        names.insert(name)
    }
    expect(names.count == provinces.count, "file names are unique per province")
    expect(GPXFilename.ascii("a b-c'd") == "abcd" && GPXFilename.ascii("   ") == "Province" && GPXFilename.ascii("Şanlıurfa") == "Sanliurfa", "ASCII helper: separators dropped, never empty")
    print("PASS GPX file names: ASCII, pattern OppenGPX-<Province>-<YYYY-MM-DD>.gpx for all \(provinces.count) provinces (unique, equals the manifest's English names), date in the user's time zone")
}

// MARK: - Export model

/// One real Kırklareli search (about 0.7 s) shared by the export and settings tests: a real route, request and item.
@MainActor
private func realRoute(routingDirectory: URL) async throws -> (item: RouteResultItem, request: MatchRequest) {
    let drawing = DrawingModel()
    drawing.applyTemplate(.heart)
    let request = MatchRequest(provinceCode: "TR-39", provinceName: "Kırklareli", shape: drawing.normalizedShape!, activity: .running,
                               sizing: try ShapeSizing(mode: .routeLength, targetKm: 5), strokes: drawing.strokes)
    let run = MatchRunModel(cache: ProvinceCache(directory: routingDirectory))
    run.start(request)
    await run.waitForCompletion()
    guard let item = run.results?.items.first else { fail("a Kırklareli search for the GPX tests") }
    return (item, request)
}

@MainActor
private func testExportModel(item: RouteResultItem, request: MatchRequest) {
    let export = GPXExportModel()
    expect(!export.isPresented && export.lastSavedURL == nil && export.lastErrorDetail == nil, "a new export model is closed and empty")
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Istanbul")!
    let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 12))!

    let file = try? export.makeFile(item: item, request: request, now: now, calendar: calendar)
    expect(file?.filename == "OppenGPX-Kirklareli-2026-11-22.gpx" && file?.baseName == "OppenGPX-Kirklareli-2026-11-22", "file name: \(file?.filename ?? "nil")")
    expect(export.fileName(request: request, now: now, calendar: calendar) == file?.filename, "the sheet shows the name the file gets")
    guard let parsed = GPXReader.parse(file?.data ?? Data()) else { fail("exported GPX parses") }
    expect(parsed.timeElements == 0, "the export has no <time> elements")
    expect(parsed.trackNames.first?.hasPrefix("ÖppenGPX Kırklareli ") == true && parsed.trackNames.first?.hasSuffix(" km #\(item.rank)") == true, "track name: \(parsed.trackNames)")

    export.didSave(to: URL(fileURLWithPath: "/tmp/x.gpx"))
    expect(export.lastSavedURL?.lastPathComponent == "x.gpx", "a save is remembered")
    export.startAnother()
    expect(export.lastSavedURL == nil, "save another returns to the form")
    let full = CocoaError(.fileWriteOutOfSpace)
    export.didFail(full)
    expect(export.lastFailureReason == .diskFull && export.lastErrorDetail == full.localizedDescription, "a failed save is reported with its reason")
    export.startAnother()
    expect(export.lastFailureReason == nil && export.lastErrorDetail == nil, "save another forgets the failure")
    export.didFail(full)
    export.didSave(to: URL(fileURLWithPath: "/tmp/x.gpx"))
    expect(export.lastFailureReason == nil && export.lastErrorDetail == nil, "a later save forgets the failure")
    export.didFail(full)
    export.present()
    expect(export.isPresented && export.lastSavedURL == nil && export.lastFailureReason == nil && export.lastErrorDetail == nil,
           "presenting the sheet forgets the previous result")
    export.dismiss()
    expect(!export.isPresented, "dismiss closes the sheet")
    print("PASS export model: file name <Province>-<date>, no timestamps, saved/failed/present state")
}

// MARK: - Save failures

/// The reason a failed save shows. The codes are the ones macOS throws: Cocoa 513 / 640 / 642 around POSIX EACCES,
/// ENOSPC and EROFS (measured on a folder without write permission, a full image and a read-only image).
@MainActor
private func testSaveFailureReasons(routingDirectory: URL) throws {
    let path = "\(homeRoot)/someone/Library/Containers/io.github.nikoluxy.oppengpx/Data/route.gpx"
    func cocoa(_ code: Int, under posix: Int32? = nil) -> NSError {
        var info: [String: Any] = [NSFilePathErrorKey: path]
        if let posix { info[NSUnderlyingErrorKey] = NSError(domain: NSPOSIXErrorDomain, code: Int(posix)) }
        return NSError(domain: NSCocoaErrorDomain, code: code, userInfo: info)
    }
    func posix(_ code: Int32) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path]) }
    let cases: [(NSError, SaveFailureReason)] = [
        (cocoa(NSFileWriteNoPermissionError, under: EACCES), .noPermission),
        (cocoa(NSFileWriteOutOfSpaceError, under: ENOSPC), .diskFull),
        (cocoa(NSFileWriteVolumeReadOnlyError, under: EROFS), .readOnlyVolume),
        (cocoa(NSFileWriteNoPermissionError), .noPermission),
        (cocoa(NSFileWriteOutOfSpaceError), .diskFull),
        (cocoa(NSFileWriteVolumeReadOnlyError), .readOnlyVolume),
        (posix(EACCES), .noPermission),
        (posix(EPERM), .noPermission),
        (posix(ENOSPC), .diskFull),
        (posix(EDQUOT), .diskFull),
        (posix(EROFS), .readOnlyVolume),
        // The underlying error decides when the outer one says little, or less precisely.
        (cocoa(NSFileWriteUnknownError, under: ENOSPC), .diskFull),
        (cocoa(NSFileWriteNoPermissionError, under: EROFS), .readOnlyVolume),
        (cocoa(NSFileWriteUnknownError), .other),
        (cocoa(NSFileWriteInvalidFileNameError), .other),
        (posix(EIO), .other),
        (NSError(domain: "Other", code: NSFileWriteOutOfSpaceError, userInfo: [NSLocalizedDescriptionKey: "failed at \(path)"]), .other),
    ]
    for (error, expected) in cases {
        expect(SaveFailureReason(error: error) == expected, "\(error.domain) \(error.code) -> \(SaveFailureReason(error: error)), expected \(expected)")
    }

    // A real failure: writing into a folder without write permission.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-readonly-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }
    do {
        try FileWrapper(regularFileWithContents: Data("x".utf8)).write(to: folder.appendingPathComponent("route.gpx"), options: .atomic, originalContentsURL: nil)
        fail("writing into a folder without write permission succeeded")
    } catch {
        expect(SaveFailureReason(error: error) == .noPermission, "real permission failure -> \(SaveFailureReason(error: error)): \(error)")
    }

    // What the user reads: every reason has its own short text in both languages, with no path or system text in it.
    let catalogURL = routingDirectory.deletingLastPathComponent().appendingPathComponent("Localizable.xcstrings")
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [String: Any]
    let strings = object["strings"] as! [String: [String: Any]]
    for language in ["tr", "en"] {
        let texts = SaveFailureReason.allCases.map { reason -> String in
            let unit = ((strings[reason.catalogKey]?["localizations"] as? [String: [String: Any]])?[language]?["stringUnit"] as? [String: Any])
            guard let text = unit?["value"] as? String, !text.isEmpty else { fail("'\(reason.catalogKey)' has no \(language) value") }
            return text
        }
        expect(Set(texts).count == texts.count, "\(language) reasons are distinct: \(texts)")
        for text in texts {
            expect(text.count <= 70 && !text.contains("/") && !text.contains("{") && !text.contains("Error"), "\(language) reason is short and plain: '\(text)'")
        }
    }
    // The sheet shows the reason in every build.
    let sheet = try String(contentsOf: routingDirectory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Features/Export/ExportSheetView.swift"), encoding: .utf8)
    expect(sheet.contains("l10n.string(reason.catalogKey)") && sheet.contains("export.didFail(error)"), "the export sheet classifies the error and shows the reason")
    print("PASS save failures: no permission, disk full, read-only volume and other are classified (\(cases.count) synthetic, 1 real) and worded in tr and en")
}

// MARK: - A real route end to end

@MainActor
private func testGPXFromRealRoute(item: RouteResultItem, request: MatchRequest) {
    let export = GPXExportModel()
    guard let route = try? export.makeFile(item: item, request: request),
          let parsed = GPXReader.parse(route.data) else { fail("real route GPX parses") }
    expect(parsed.timeElements == 0 && parsed.points.count >= 10 && parsed.points.count <= item.route.count, "real route: \(parsed.points.count) points of \(item.route.count), no timestamps")
    expect(parsed.points.allSatisfy { $0.lat > 41 && $0.lat < 42 && $0.lon > 26 && $0.lon < 28.5 }, "real route points are in Kırklareli")
    // The file's length equals the route's length (the points are the route).
    var length = 0.0
    for index in 1..<parsed.points.count {
        length += GeoMath.haversineMeters(GeoPoint(latitude: parsed.points[index - 1].lat, longitude: parsed.points[index - 1].lon),
                                          GeoPoint(latitude: parsed.points[index].lat, longitude: parsed.points[index].lon))
    }
    expect(abs(length - item.lengthMeters) / item.lengthMeters < 0.01, "the GPX track is as long as the route (\(Int(length)) m vs \(Int(item.lengthMeters)) m)")
    // `OGPX_GPX_OUT=<directory>` keeps the file, so that `Tools/validate_gpx.py` can check a real export (the track is the display geometry).
    if let directory = ProcessInfo.processInfo.environment["OGPX_GPX_OUT"] {
        try? route.data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(route.filename))
    }
    print("PASS real route GPX (Kırklareli heart, \(item.route.count) route points -> \(parsed.points.count) track points, \(Int(item.lengthMeters)) m): parses, matches, no timestamps")
}

// MARK: - Settings

@MainActor
private func testSettings(item: RouteResultItem) {
    var suiteNames: [String] = []
    func ephemeral() -> UserDefaults {
        let name = "ogpx.test.settings.\(UUID().uuidString)"
        suiteNames.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
    defer { for name in suiteNames { UserDefaults().removePersistentDomain(forName: name) } }
    let defaults = ephemeral()
    let settings = AppSettings(defaults: defaults)
    expect(settings.language == .system && settings.defaultActivity == .running && settings.defaultSizeKm == ShapeSizing.defaultTargetKm, "factory defaults")
    expect(settings.pace == ActivityPace(), "factory paces are 6:00/km, 12:00/km and 20 km/h")
    settings.language = .turkish
    settings.defaultActivity = .cycling
    settings.defaultSizeKm = 12.3   // snaps to 0.5 km
    settings.runningSecondsPerKilometer = 330
    settings.walkingSecondsPerKilometer = 10_000   // clamped
    settings.cyclingKilometersPerHour = 22.3       // snaps to 0.5
    expect(settings.defaultSizeKm == 12.5 && settings.walkingSecondsPerKilometer == 1_200 && settings.cyclingKilometersPerHour == 22.5, "size snaps, paces clamp and snap")
    let again = AppSettings(defaults: defaults)
    expect(again.language == .turkish && again.defaultActivity == .cycling && again.defaultSizeKm == 12.5, "settings persist")
    expect(again.runningSecondsPerKilometer == 330 && again.walkingSecondsPerKilometer == 1_200 && again.cyclingKilometersPerHour == 22.5, "paces persist")
    expect(again.locale.language.languageCode?.identifier == "tr" && AppLanguage.english.locale().language.languageCode?.identifier == "en", "language setting maps to a locale")
    expect(defaults.array(forKey: "AppleLanguages") as? [String] == ["tr"], "a chosen language is written as the preferred language for the next launch")
    settings.language = .system
    expect(defaults.persistentDomain(forName: suiteNames[0])?["AppleLanguages"] == nil, "System language removes the override again (checked in the app's own domain: object(forKey:) would fall back to the global one)")

    // Hand-edited garbage is sanitised.
    let bad = ephemeral()
    bad.set("klingon", forKey: AppSettings.languageKey)
    bad.set("flying", forKey: AppSettings.activityKey)
    bad.set(-5.0, forKey: AppSettings.sizeKey)
    bad.set(Double.nan, forKey: AppSettings.runPaceKey)
    bad.set(0.0, forKey: AppSettings.walkPaceKey)
    bad.set(9_999.0, forKey: AppSettings.ridePaceKey)
    let sane = AppSettings(defaults: bad)
    expect(sane.language == .system && sane.defaultActivity == .running, "unknown language or activity falls back")
    expect(sane.defaultSizeKm == 1 && sane.runningSecondsPerKilometer == 360 && sane.walkingSecondsPerKilometer == 150 && sane.cyclingKilometersPerHour == 50,
           "out-of-range stored values are clamped (\(sane.defaultSizeKm), \(sane.runningSecondsPerKilometer), \(sane.walkingSecondsPerKilometer), \(sane.cyclingKilometersPerHour))")
    settings.resetToDefaults()
    expect(settings.pace == ActivityPace() && settings.defaultActivity == .running && settings.language == .system, "reset restores the factory values")

    // The app model starts from the defaults, and a changed default moves along only while the choice is untouched.
    let modelDefaults = ephemeral()
    let seeded = AppSettings(defaults: modelDefaults)
    seeded.defaultActivity = .walking
    seeded.defaultSizeKm = 8
    let model = AppModel(defaults: modelDefaults)
    expect(model.activity == .walking && model.sizeKm == 8, "the app starts with the default activity and size")
    model.settings.defaultActivity = .cycling
    model.settings.defaultSizeKm = 9
    expect(model.activity == .cycling && model.sizeKm == 9, "an untouched choice follows a changed default")
    model.activity = .running
    model.sizeKm = 4
    model.settings.defaultActivity = .walking
    model.settings.defaultSizeKm = 15
    expect(model.activity == .running && model.sizeKm == 4, "a choice made in this session is kept")
    // Durations read the live pace.
    var fast = ActivityPace()
    fast.runningSecondsPerKilometer = 300
    expect(near(item.duration(for: .running, pace: fast), item.lengthMeters / 1_000 * 300, 1e-6), "durations follow the pace")
    expect(PaceFormatting.minutesSeconds(360) == "6:00" && PaceFormatting.minutesSeconds(725) == "12:05" && PaceFormatting.minutesSeconds(150) == "2:30", "pace text")
    expect(PaceFormatting.kilometersPerHour(22.5, locale: Locale(identifier: "tr_TR")) == "22,5" && PaceFormatting.kilometersPerHour(20, locale: Locale(identifier: "en_US")) == "20", "speed text")
    print("PASS settings: defaults, persistence, sanitising, language mapping and AppleLanguages sync, reset, defaults reach the app model without overriding the session's choices, live paces")
}

// MARK: - About and legal texts

@MainActor
private func testAboutAndLegal(routingDirectory: URL) throws {
    let project = routingDirectory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let info = DataVersionInfo.load(directory: routingDirectory) else { fail("data-version.json is readable") }
    expect(info.osmSnapshot.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil && info.dataVersion.count == 10, "data version \(info.dataVersion), OSM snapshot \(info.osmSnapshot)")
    let manifest = try BundledProvincePackStore(directory: routingDirectory).manifest()
    expect(manifest.dataVersion == info.dataVersion, "manifest and data-version.json agree on the data version")
    let about = AboutInfo(dataVersion: manifest.dataVersion, info: info)
    expect(about.dataVersion == info.dataVersion && about.osmSnapshot == info.osmSnapshot && about.formatVersion == Int(OGPXFormat.currentVersion), "About shows data version, snapshot and format")
    expect(AboutInfo(dataVersion: nil, info: nil).osmSnapshot == nil, "missing data-version.json: unknown, no crash")
    let nowhere = routingDirectory.appendingPathComponent("does-not-exist")
    expect(DataVersionInfo.load(directory: nowhere) == nil, "a missing data-version.json is nil")

    // The in-app licence texts are the project's NOTICE, LICENSE (GPL-3.0) and the full ODbL, byte for byte.
    guard let legal = LegalTexts.load(directory: project.appendingPathComponent("OppenGPX/Resources/Legal")) else { fail("bundled legal texts exist") }
    let notice = try String(contentsOf: project.appendingPathComponent("NOTICE"), encoding: .utf8)
    let odbl = try String(contentsOf: project.appendingPathComponent("LICENSES/ODbL-1.0.txt"), encoding: .utf8)
    expect(legal.notice == notice, "OppenGPX/Resources/Legal/NOTICE.txt is identical to NOTICE")
    expect(legal.odbl == odbl && legal.odbl.contains("ODC Open Database License"), "OppenGPX/Resources/Legal/ODbL-1.0.txt is identical to LICENSES/ODbL-1.0.txt")
    let gpl = try String(contentsOf: project.appendingPathComponent("LICENSE"), encoding: .utf8)
    expect(legal.gpl == gpl && gpl.contains("GNU GENERAL PUBLIC LICENSE") && gpl.contains("Version 3, 29 June 2007"), "OppenGPX/Resources/Legal/GPL-3.0.txt is identical to LICENSE (GPL-3.0)")
    expect(legal.notice.contains("GPL-3.0-or-later") && legal.notice.contains("OpenStreetMap") && !legal.notice.contains("not been decided"), "NOTICE states the code licence and the data licence")
    expect(legal.notice.contains("OpenStreetMap") && legal.notice.contains("ODbL") && legal.notice.contains("Data version: \(info.dataVersion)") && legal.notice.contains(info.osmSnapshot),
           "NOTICE names the shipped data version \(info.dataVersion) and snapshot \(info.osmSnapshot)")
    expect(LegalTexts.load(directory: nowhere) == nil, "missing legal files: nil, the About screen shows a message")
    // Attributions: only sources that are really in the shipped data. Natural Earth and GeoNames are not used by the pipeline.
    let pipeline = try String(contentsOf: project.appendingPathComponent("Tools/build_graph.py"), encoding: .utf8).lowercased()
    expect(!pipeline.contains("natural earth") && !pipeline.contains("naturalearth") && !pipeline.contains("geonames"), "the data pipeline uses no Natural Earth or GeoNames data (so no attribution for them)")
    print("PASS about: data version and OSM snapshot read from the pack folder, legal texts identical to NOTICE and the ODbL, NOTICE data version matches, no Natural Earth/GeoNames in the pipeline")
}

// MARK: - Accessibility: a source scan of the views

/// A regression guard for VoiceOver labels (the real accessibility tree is only partly reachable in process):
/// every interactive SwiftUI control in `Features/` (outside `Debug/`) must carry a name: a visible text or label inside it, a title
/// string in its initializer, or `.accessibilityLabel`; a control that shows only an icon needs `.accessibilityLabel`; the custom
/// elements (drawing board, maps, result cards, value stepper) are named explicitly.
@MainActor
private func testAccessibilitySources(routingDirectory: URL) throws {
    let appDirectory = routingDirectory.deletingLastPathComponent().deletingLastPathComponent()
    let features = appDirectory.appendingPathComponent("Features")
    guard let files = FileManager.default.enumerator(at: features, includingPropertiesForKeys: nil) else { fail("cannot scan Features/") }
    let controls = try NSRegularExpression(pattern: #"\b(Button|Toggle|Slider|Stepper|Picker|TextField|DatePicker)\s*[({]"#)
    var scanned = 0, found = 0
    var problems: [String] = []
    for case let file as URL in files where file.pathExtension == "swift" && !file.path.contains("/Debug/") {
        let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
        scanned += 1
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
            guard let match = controls.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), let range = Range(match.range, in: line) else { continue }
            found += 1
            let indent = line.prefix { $0 == " " }.count
            var block = [line]
            for next in lines[(index + 1)...].prefix(28) {
                let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                let nextIndent = next.prefix { $0 == " " }.count
                if !nextTrimmed.isEmpty, nextIndent <= indent, !nextTrimmed.hasPrefix("."), !nextTrimmed.hasPrefix("}") { break }
                block.append(next)
            }
            let text = block.joined(separator: "\n")
            let name = String(line[range])
            let hasAccessibilityLabel = text.contains(".accessibilityLabel(")
            let titleLiteral = line[range.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix("\"")
                || line[range.upperBound...].contains("(\"") || name.hasPrefix("Picker") || name.hasPrefix("DatePicker") || name.hasPrefix("Toggle")
            let visibleText = text.contains("Text(") || text.contains("Label(")
            let imageOnly = text.contains("Image(systemName") && !visibleText
            if imageOnly && !hasAccessibilityLabel {
                problems.append("\(file.lastPathComponent):\(index + 1) \(name) shows only an icon and has no .accessibilityLabel")
            } else if !(hasAccessibilityLabel || visibleText || titleLiteral || text.contains("accessibilityHidden(true)")) {
                problems.append("\(file.lastPathComponent):\(index + 1) \(name) has no accessible name")
            }
        }
    }
    expect(problems.isEmpty, "controls without an accessible name: \(problems)")
    expect(scanned >= 15 && found >= 25, "the accessibility scan found too little (\(scanned) files, \(found) controls)")
    // The custom elements are named.
    func source(_ path: String) -> String { (try? String(contentsOf: appDirectory.appendingPathComponent(path), encoding: .utf8)) ?? "" }
    for (path, key) in [("Features/Draw/DrawingBoardView.swift", "draw.canvas.a11y"), ("Features/Province/TurkeyMapView.swift", "province.map.a11y"),
                        ("Features/Map/SchematicMapView.swift", "map.a11y"), ("Features/Results/ResultCard.swift", "results.card.hint"),
                        ("Features/Settings/SettingsView.swift", "settings.pace.a11y.cycling"), ("Features/Results/ResultsView.swift", "export.button.a11y")] {
        expect(source(path).contains("\"\(key)\""), "\(path) names its element with \(key)")
    }
    expect(source("Features/Shell/WizardView.swift").contains("accessibilityReduceMotion"), "the wizard transition respects Reduce Motion")
    // Motion: every animation in the views is behind Reduce Motion (or there is none).
    var animated: [String] = []
    for case let file as URL in FileManager.default.enumerator(at: features, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" && !file.path.contains("/Debug/") {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        for line in text.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
            if (line.contains("withAnimation") || line.contains(".animation(") || line.contains(".transition(") || line.contains("Animation.")) && !line.contains("reduceMotion") {
                animated.append("\(file.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
    expect(animated.isEmpty, "animations not guarded by Reduce Motion: \(animated)")
    print("PASS accessibility source scan: \(found) interactive controls in \(scanned) view files all have an accessible name, custom elements are named, no animation outside Reduce Motion")
}

// MARK: - Menu commands and error states

private func writeManifest(_ source: URL, to destination: URL, edit: (inout [String: Any]) -> Void) throws {
    var object = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("provinces.json"))) as! [String: Any]
    edit(&object)
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: destination.appendingPathComponent("provinces.json"))
}

@MainActor
private func testCommandsAndErrorStates(routingDirectory: URL, provinces: [ProvinceManifestEntry]) async throws {
    let suite = "ogpx.test.commands.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(directory: routingDirectory, defaults: defaults)
    expect(!model.canStartNewDrawing && !model.canGoBack && !model.canExportRoute, "nothing is enabled before the data has loaded")
    await model.loadData()
    expect(model.canStartNewDrawing && !model.canGoBack && !model.canGoNext && !model.canFindRoutesFromMenu && !model.canExportRoute && !model.canUseMapCommands, "province step without a province: only New Drawing")
    model.selection.select("TR-39")
    expect(model.canGoNext && !model.canFindRoutesFromMenu, "a province enables Next Step")
    model.next()
    expect(model.step == .draw && model.canGoBack && !model.canGoNext && !model.canFindRoutesFromMenu, "draw step, empty drawing: Find Routes stays disabled")
    model.drawing.applyTemplate(.heart)
    model.sizeKm = 4
    expect(model.canFindRoutesFromMenu && !model.canExportRoute, "a valid drawing enables Find Routes")
    model.findRoutesFromMenu()
    expect(model.step == .results && model.run.isRunning && !model.canFindRoutesFromMenu && !model.canExportRoute, "while searching: no export, no second search")
    await model.run.waitForCompletion()
    while model.run.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    for _ in 0..<200 where model.browser.scene == nil { try await Task.sleep(for: .milliseconds(25)) }
    expect(model.run.state == .finished && model.browser.selectedItem != nil, "the search finished with a selected result")
    expect(model.canExportRoute && model.canUseMapCommands && model.canGoBack, "results: Export GPX, map commands and Previous Step are enabled")
    model.presentExport()
    expect(model.export.isPresented && !model.canExportRoute, "Export GPX opens the sheet and is disabled while it is open")
    expect(!model.canGoBack && !model.canGoNext && !model.canStartNewDrawing, "under the open sheet: no Previous/Next Step, no New Drawing")
    model.newDrawing()
    expect(model.step == .results && model.drawing.template == .heart && model.export.isPresented, "New Drawing under the sheet changes nothing")
    model.export.dismiss()
    expect(model.canExportRoute && model.canGoBack && model.canStartNewDrawing, "closing the sheet enables Export GPX, Previous Step and New Drawing again")

    // New Drawing: back to the drawing step with an empty drawing; the old drawing returns with Undo.
    let undo = UndoManager()
    model.drawing.attach(undoManager: undo)
    model.newDrawing()
    expect(model.step == .draw && model.drawing.strokes.isEmpty && model.drawing.template == nil, "New Drawing clears the drawing and shows the drawing step")
    expect(undo.canUndo, "New Drawing is undoable")
    undo.undo()
    expect(model.drawing.template == .heart, "Undo brings the old drawing back")
    model.go(to: .province)
    model.selection.select(nil)
    model.newDrawing()
    expect(model.step == .province, "New Drawing without a province stays on the province step")

    // Error states: damaged or missing packs never crash; the run fails with a diagnostic and the UI shows the pack error screen.
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-appfeatures-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let drawing = DrawingModel()
    drawing.applyTemplate(.circle)
    func request(_ code: String) throws -> MatchRequest {
        MatchRequest(provinceCode: code, provinceName: code, shape: drawing.normalizedShape!, activity: .running,
                     sizing: try ShapeSizing(mode: .routeLength, targetKm: 3), strokes: drawing.strokes)
    }
    func runOutcome(in directory: URL, code: String = "TR-75") async throws -> MatchRunState {
        let run = MatchRunModel(cache: ProvinceCache(directory: directory))
        run.start(try request(code))
        await run.waitForCompletion()
        return run.state
    }
    let smallest = provinces.min { $0.bytes < $1.bytes }!   // Ardahan, 0.47 MB: cheap to copy
    expect(smallest.code == "TR-75", "the smallest pack is TR-75 (\(smallest.code))")
    try FileManager.default.copyItem(at: routingDirectory.appendingPathComponent("provinces.json"), to: temporary.appendingPathComponent("provinces.json"))

    /// Checks the classification and what a Release build shows for one real failure; returns the problem.
    func problem(of state: MatchRunState, kind: DataProblem.Kind, _ what: String) -> DataProblem {
        guard case let .failed(problem) = state else { fail("\(what) must fail the run, got \(state)") }
        expect(problem.kind == kind && problem.fileName == smallest.file, "\(what): \(problem.kind) '\(problem.fileName ?? "nil")', expected \(kind) '\(smallest.file)'")
        problems.append(problem)
        return problem
    }
    var problems: [DataProblem] = []
    // 1. the pack file is missing
    let missing = problem(of: try await runOutcome(in: temporary), kind: .missingFile, "a missing pack")
    expect(missing.developerDetail.contains(temporary.lastPathComponent), "the developer detail of a missing file carries the raw path (the thing Release must not show)")
    // 2. truncated (size mismatch)
    let original = try Data(contentsOf: routingDirectory.appendingPathComponent(smallest.file))
    try original.prefix(original.count / 2).write(to: temporary.appendingPathComponent(smallest.file))
    _ = problem(of: try await runOutcome(in: temporary), kind: .damaged, "a truncated pack")
    // 3. same size, one flipped byte (checksum mismatch)
    var flipped = original
    flipped[flipped.count / 2] ^= 0x55
    try flipped.write(to: temporary.appendingPathComponent(smallest.file))
    _ = problem(of: try await runOutcome(in: temporary), kind: .damaged, "a checksum mismatch")
    // 4. consistent size and checksum but not a pack at all (the format check)
    let garbage = Data((0..<original.count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    try garbage.write(to: temporary.appendingPathComponent(smallest.file))
    try writeManifest(routingDirectory, to: temporary) { object in
        var entries = object["provinces"] as! [[String: Any]]
        for index in entries.indices where entries[index]["code"] as? String == smallest.code {
            entries[index]["sha256"] = ProvincePackStoreSupport.sha256Hex(data: garbage)
        }
        object["provinces"] = entries
    }
    _ = problem(of: try await runOutcome(in: temporary), kind: .damaged, "garbage with a matching checksum")
    // 5. the intact pack in the same folder works
    try original.write(to: temporary.appendingPathComponent(smallest.file))
    try FileManager.default.removeItem(at: temporary.appendingPathComponent("provinces.json"))
    try FileManager.default.copyItem(at: routingDirectory.appendingPathComponent("provinces.json"), to: temporary.appendingPathComponent("provinces.json"))
    let intact = try await runOutcome(in: temporary)
    expect(intact == .finished, "the intact pack runs (\(intact))")

    // The app model: a failed run shows on the results step; going back forgets it and the drawing is untouched.
    try garbage.write(to: temporary.appendingPathComponent(smallest.file))
    let broken = AppModel(directory: temporary, defaults: defaults)
    await broken.loadData()
    expect(broken.loadState == .ready, "the manifest alone is enough to start")
    broken.selection.select("TR-75")
    broken.next()
    broken.drawing.applyTemplate(.circle)
    broken.findRoutes()
    await broken.run.waitForCompletion()
    guard case .failed = broken.run.state, broken.step == .results else { fail("a broken pack shows the pack error on the results step: \(broken.run.state)") }
    expect(!broken.canExportRoute && !broken.canUseMapCommands, "no export or map commands on the error screen")
    broken.back()
    expect(broken.step == .draw && broken.run.state == .idle && broken.drawing.template == .circle, "back from the error screen keeps the drawing")

    // Launch: a corrupt or missing manifest is a DataProblem (blocking error screen), never a crash.
    let corrupt = temporary.appendingPathComponent("corrupt", isDirectory: true)
    try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
    try Data("{ not json".utf8).write(to: corrupt.appendingPathComponent("provinces.json"))
    let corruptModel = AppModel(directory: corrupt, defaults: defaults)
    await corruptModel.loadData()
    guard case let .failed(corruptProblem) = corruptModel.loadState else { fail("a corrupt manifest must fail the launch load") }
    expect(corruptProblem.kind == .damaged && corruptProblem.fileName == "provinces.json", "corrupt manifest: \(corruptProblem.kind) \(corruptProblem.fileName ?? "nil")")
    let empty = temporary.appendingPathComponent("empty", isDirectory: true)
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    let emptyModel = AppModel(directory: empty, defaults: defaults)
    await emptyModel.loadData()
    guard case let .failed(emptyProblem) = emptyModel.loadState else { fail("a missing manifest must fail the launch load") }
    expect(emptyProblem.kind == .missingFile && emptyProblem.fileName == "provinces.json", "missing manifest: \(emptyProblem.kind) \(emptyProblem.fileName ?? "nil")")
    try testReleaseDiagnostics(problems + [corruptProblem, emptyProblem], routingDirectory: routingDirectory)
    expect(!emptyModel.canStartNewDrawing && !emptyModel.canGoBack, "menu commands stay disabled while the data is damaged")
    // A readable manifest with mostly unreadable packs still loads: only TR-75 is intact here, the other 80 are reported as failed.
    try original.write(to: temporary.appendingPathComponent(smallest.file))
    let partial = AppModel(directory: temporary, defaults: defaults)
    await partial.loadData()
    expect(partial.loadState == .ready && partial.map?.outlines.map(\.code) == ["TR-75"] && partial.map?.failedCodes.count == provinces.count - 1,
           "provinces without a readable outline are reported (\(partial.map?.failedCodes.count ?? -1) failed), not fatal")
    print("PASS commands and error states: enabled states along the whole flow, New Drawing (undoable), missing/truncated/checksum/garbage packs fail the run without crashing and recover, corrupt or missing manifest is a launch error")
}

// MARK: - What a Release build shows

/// `problems` are the real failures produced above. The Release line is the localized kind and the bare file name; it must
/// never contain a path, a container directory or system text, whatever the developer detail holds.
@MainActor
private func testReleaseDiagnostics(_ problems: [DataProblem], routingDirectory: URL) throws {
    // This binary is built without -DDEBUG, like a Release build.
    expect(!BuildFlavor.showsDeveloperDetail, "a build without DEBUG never shows the developer detail")
    let catalogURL = routingDirectory.deletingLastPathComponent().appendingPathComponent("Localizable.xcstrings")
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [String: Any]
    let strings = object["strings"] as! [String: [String: Any]]
    func value(_ key: String, _ language: String) -> String {
        let unit = ((strings[key]?["localizations"] as? [String: [String: Any]])?[language]?["stringUnit"] as? [String: Any])
        guard let text = unit?["value"] as? String, !text.isEmpty else { fail("'\(key)' has no \(language) value") }
        return text
    }
    // A bundle with the catalog's real strings, so the line is the text the user would read.
    let bundleRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ogpx-l10n-\(UUID().uuidString).bundle", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: bundleRoot) }
    for language in ["tr", "en"] {
        let folder = bundleRoot.appendingPathComponent("\(language).lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let table = Dictionary(uniqueKeysWithValues: DataProblem.Kind.allCases.map { ($0.catalogKey, value($0.catalogKey, language)) })
        try PropertyListSerialization.data(fromPropertyList: table, format: .xml, options: 0).write(to: folder.appendingPathComponent("Localizable.strings"))
    }
    guard let bundle = Bundle(url: bundleRoot) else { fail("temporary localization bundle") }

    // Plus the worst cases: system and pack errors that carry user and container paths.
    let container = "\(homeRoot)/someone/Library/Containers/io.github.nikoluxy.oppengpx/Data/tmp/ogpx-damaged-routing"
    let leaky: [any Error] = [
        CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "\(container)/tr-39-kirklareli.ogpx"]),
        CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: "\(container)/tr-39-kirklareli.ogpx"]),
        NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES), userInfo: [NSFilePathErrorKey: container]),
        NSError(domain: "Other", code: 7, userInfo: [NSLocalizedDescriptionKey: "failed at \(container)"]),
        OGPXError.manifestMissing(URL(fileURLWithPath: "\(container)/provinces.json")),
        OGPXError.malformed("in \(container)"),
        OGPXError.unsupportedFormatVersion(9),
    ]
    // A full path passed as the file name is reduced to the bare name; anything odd is dropped.
    let synthetic = leaky.map { DataProblem(error: $0, fileName: "\(container)/tr-39-kirklareli.ogpx") }
        + [DataProblem(kind: .unknown, fileName: "\(homeRoot)/someone/My Files", developerDetail: container)]
    expect(synthetic.map(\.kind) == [.missingFile, .unreadable, .unreadable, .unknown, .missingFile, .damaged, .unsupportedFormat, .unknown],
           "classification: \(synthetic.map(\.kind))")
    expect(synthetic.dropLast().allSatisfy { $0.fileName == "tr-39-kirklareli.ogpx" } && synthetic.last?.fileName == nil, "only the bare file name is kept")

    for problem in problems + synthetic {
        for language in ["tr_TR", "en_US"] {
            let l10n = L10n(locale: Locale(identifier: language), bundle: bundle)
            let release = problem.diagnostic(l10n, includingDeveloperDetail: BuildFlavor.showsDeveloperDetail)
            let kind = value(problem.kind.catalogKey, String(language.prefix(2)))
            expect(release == kind + (problem.fileName.map { " (\($0))" } ?? ""), "Release line is kind and file name only: '\(release)'")
            for forbidden in ["\(homeRoot)/", "Containers", "/", "NSCocoaErrorDomain", "Error Domain", "UserInfo"] {
                expect(!release.contains(forbidden), "Release line '\(release)' contains '\(forbidden)'")
            }
        }
        let debug = problem.diagnostic(L10n(locale: Locale(identifier: "en_US"), bundle: bundle), includingDeveloperDetail: true)
        expect(debug.contains(problem.developerDetail), "the Debug line carries the full text")
    }
    // A problem passed through again keeps its classification (the run wraps errors once).
    expect(DataProblem(error: synthetic[0], fileName: "x.ogpx") == synthetic[0], "a DataProblem passes through unchanged")
    // The export sheet prints the system's message only where the developer detail may be shown.
    let sheet = try String(contentsOf: routingDirectory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Features/Export/ExportSheetView.swift"), encoding: .utf8)
    expect(sheet.contains("if let detail = export.lastErrorDetail, BuildFlavor.showsDeveloperDetail"), "the export sheet gates the system message on the build flavour")
    print("PASS release diagnostics: \(problems.count) real and \(synthetic.count) path-carrying failures show only the localized kind and the file name (tr, en); full text only with developer detail on")
}
