import Foundation
import Observation

/// The three wizard steps.
public enum WizardStep: Int, CaseIterable, Sendable {
    case province, draw, results
}

public enum DataLoadState: Equatable, Sendable {
    case loading
    case ready
    case failed(DataProblem)
}

/// Everything read from the packs at launch.
public struct LoadedAppData: Sendable {
    public let catalog: ProvinceCatalog
    public let map: TurkeyMapData
    public let dataVersion: String
    /// From `data-version.json` (nil when that file is missing or unreadable).
    public let dataInfo: DataVersionInfo?
}

public enum AppDataLoader {
    /// Reads the manifest and the overview map outlines. Runs off the main thread.
    @concurrent
    public static func load(directory: URL?) async throws -> LoadedAppData {
        let store = BundledProvincePackStore(directory: directory)
        let manifest: ProvinceManifest
        do {
            manifest = try store.manifest()
        } catch {
            throw DataProblem(error: error, fileName: "provinces.json")
        }
        guard manifest.formatVersion == OGPXFormat.currentVersion else {
            throw DataProblem(kind: .unsupportedFormat, fileName: "provinces.json",
                              developerDetail: "unsupported pack format \(manifest.formatVersion)")
        }
        guard !manifest.provinces.isEmpty else {
            throw DataProblem(kind: .damaged, fileName: "provinces.json", developerDetail: "provinces.json lists no provinces")
        }
        return LoadedAppData(catalog: ProvinceCatalog(entries: manifest.provinces),
                             map: TurkeyMapData.load(entries: manifest.provinces, store: store),
                             dataVersion: manifest.dataVersion,
                             dataInfo: DataVersionInfo.load(directory: store.directory))
    }
}

/// App-level state: the wizard step, the province selection, the drawing and the search parameters.
@MainActor
@Observable
public final class AppModel {
    public static let sizeRangeKm = ShapeSizing.allowedRangeKm
    public static let sizeStepKm = 0.5

    public private(set) var step: WizardStep = .province {
        // Leaving the results screen cancels the map's tile and raster renders in flight; coming back renders the view again.
        didSet { if step != oldValue { browser.setActive(step == .results) } }
    }
    public private(set) var loadState: DataLoadState = .loading
    public private(set) var map: TurkeyMapData?
    public private(set) var dataVersion: String?
    public private(set) var dataInfo: DataVersionInfo?

    public let selection: ProvinceSelectionModel
    public let drawing = DrawingModel()
    /// The Write mode's text; the drawing and the text keep their content while the other mode is shown.
    public let writing = TextModel()
    /// Which of the two the drawing step shows, and which one "Find routes" searches.
    public var inputMode: InputMode = .draw
    /// User settings (language, defaults, paces) and the GPX export sheet.
    public let settings: AppSettings
    public let export = GPXExportModel()
    /// The matching run (progress, cancel, results) and the results browser (selection, map camera).
    public let run: MatchRunModel
    public let browser: ResultsBrowserModel
    public var activity: RoutingActivity = .running
    /// Target route length in kilometres (1...30 in 0.5 steps).
    public var sizeKm: Double = ShapeSizing.defaultTargetKm {
        didSet {
            let fixed = Self.snappedSize(sizeKm)
            if fixed != sizeKm { sizeKm = fixed }
        }
    }

    @ObservationIgnored private let directory: URL?

    public init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.directory = directory
        selection = ProvinceSelectionModel(defaults: defaults)
        let settings = AppSettings(defaults: defaults)
        self.settings = settings
        let cache = ProvinceCache(directory: directory)
        run = MatchRunModel(cache: cache)
        browser = ResultsBrowserModel(cache: cache)
        browser.setActive(false)   // the app starts on the province step: the results screen is not on screen (`step`'s didSet does not run in init)
        run.onFinished = { [browser] results in browser.show(results) }
        // Undo and redo act on the last change, whichever mode made it: show that mode.
        drawing.onHistoryApplied = { [weak self] in self?.inputMode = .draw }
        writing.onHistoryApplied = { [weak self] in self?.inputMode = .write }
        activity = settings.defaultActivity
        sizeKm = settings.defaultSizeKm
        // A changed default moves the current choice along only if the user had not changed it in this session.
        settings.onDefaultActivityChange = { [weak self] old, new in
            if let self, self.activity == old { self.activity = new }
        }
        settings.onDefaultSizeChange = { [weak self] old, new in
            if let self, self.sizeKm == old { self.sizeKm = new }
        }
    }

    // MARK: Data

    /// Loads the manifest and the overview map (off the main thread). Call once at launch.
    public func loadData() async {
        loadState = .loading
        do {
            let data = try await AppDataLoader.load(directory: directory)
            selection.setCatalog(data.catalog)
            map = data.map
            dataVersion = data.dataVersion
            dataInfo = data.dataInfo
            loadState = .ready
        } catch {
            loadState = .failed(DataProblem(error: error, fileName: nil))
        }
    }

    /// What the About screen shows (version numbers come from the bundle).
    public func aboutInfo(bundle: Bundle = .main) -> AboutInfo {
        AboutInfo(bundle: bundle, dataVersion: dataVersion, info: dataInfo)
    }

    // MARK: Parameters

    /// Clamps to 1...30 km and rounds to 0.5 km.
    public static func snappedSize(_ value: Double) -> Double {
        guard value.isFinite else { return ShapeSizing.defaultTargetKm }
        let clamped = min(max(value, sizeRangeKm.lowerBound), sizeRangeKm.upperBound)
        return (clamped / sizeStepKm).rounded() * sizeStepKm
    }

    /// The sizing request for the matcher: size is the total route length.
    public var sizing: ShapeSizing {
        (try? ShapeSizing(mode: .routeLength, targetKm: sizeKm)) ?? .default
    }

    // MARK: Navigation

    public var canAdvance: Bool {
        switch step {
        case .province: return selection.selected != nil
        case .draw: return canFindRoutes
        case .results: return false
        }
    }

    /// "Rotaları bul" is enabled only with a province and a valid drawing.
    public var canFindRoutes: Bool {
        currentRequest != nil
    }

    /// The matcher request for the current province, drawing or text, activity and size (nil until all are valid).
    public var currentRequest: MatchRequest? {
        guard let province = selection.selected else { return nil }
        switch inputMode {
        case .draw:
            guard let shape = drawing.normalizedShape else { return nil }
            return MatchRequest(provinceCode: province.code, provinceName: province.nameTr, shape: shape,
                                activity: activity, sizing: sizing, strokes: drawing.strokes)
        case .write:
            guard let text = writing.textShape, let size = writing.size else { return nil }
            return MatchRequest(provinceCode: province.code, provinceName: province.nameTr, shape: text.shape,
                                activity: activity, sizing: size.sizing, strokes: [],
                                text: TextRequest(shape: text, letterHeightMeters: size.letterHeightMeters))
        }
    }

    public func canGo(to target: WizardStep) -> Bool {
        if target == step { return true }
        switch target {
        case .province: return true
        case .draw: return selection.selected != nil
        // Results exist only for exactly the current request; any change needs a new search ("Rotaları bul").
        case .results: return currentRequest.map { run.hasResults(for: $0) } ?? false
        }
    }

    public func go(to target: WizardStep) {
        guard canGo(to: target) else { return }
        leaveResultsIfNeeded(for: target)
        step = target
    }

    public func next() {
        guard canAdvance, let target = WizardStep(rawValue: step.rawValue + 1) else { return }
        if target == .results { findRoutes() } else { step = target }
    }

    public func back() {
        guard let target = WizardStep(rawValue: step.rawValue - 1) else { return }
        leaveResultsIfNeeded(for: target)
        step = target
    }

    /// Starts the search (or shows the finished results of an identical request) and moves to the results step.
    public func findRoutes() {
        guard let request = currentRequest else { return }
        if !run.hasResults(for: request) { run.start(request) }
        step = .results
    }

    // MARK: Menu commands (enabled state and actions; the menu bar and the buttons share them)

    /// ⌘N: a fresh drawing, or in Write mode a fresh text (the other mode's content stays). The old one is cleared through
    /// the undo manager (so ⌘Z brings it back); a running search is cancelled; the wizard goes to the drawing step (or to the province step while no province is chosen). Not while the export
    /// sheet is open: nothing may change underneath it.
    public var canStartNewDrawing: Bool { loadState == .ready && !export.isPresented }

    public func newDrawing() {
        guard canStartNewDrawing else { return }
        leaveResultsIfNeeded(for: .draw)
        switch inputMode {
        case .draw: drawing.clear()
        case .write: writing.clear()
        }
        step = selection.selected == nil ? .province : .draw
    }

    /// ⌘R: "Rotaları bul" from the drawing step.
    public var canFindRoutesFromMenu: Bool { loadState == .ready && step == .draw && canFindRoutes }

    public func findRoutesFromMenu() {
        guard canFindRoutesFromMenu else { return }
        findRoutes()
    }

    /// ⌘E: export the selected result (results step, finished search, a selected route, sheet not open).
    public var canExportRoute: Bool {
        loadState == .ready && step == .results && run.state == .finished && browser.selectedItem != nil && !export.isPresented
    }

    public func presentExport() {
        guard canExportRoute else { return }
        export.present()
    }

    /// Previous / Next Step (menu items and both shortcuts); also disabled while the export sheet is open.
    public var canGoBack: Bool { loadState == .ready && step != .province && !export.isPresented }
    public var canGoNext: Bool { loadState == .ready && step == .province && canAdvance && !export.isPresented }

    /// Map zoom and "fit route" (⌘+, ⌘-, ⌘0) work on the results screen once the map is there.
    public var canUseMapCommands: Bool { loadState == .ready && step == .results && browser.scene != nil && browser.selectedItem != nil }

    /// Cancel from the progress screen: stops the run and returns to the drawing, which is untouched.
    public func cancelSearch() {
        run.cancel()
        step = .draw
    }

    /// Leaving the results step cancels a running search and forgets a failed one; finished results are kept.
    private func leaveResultsIfNeeded(for target: WizardStep) {
        guard step == .results, target != .results else { return }
        if run.isRunning { run.cancel() } else if case .failed = run.state { run.reset() }
    }
}
