import Foundation

// MARK: - Public types

/// Where a province's outline came from (or why there is none).
public enum BoundarySource: Sendable, Equatable {
    /// Decoded from the pack's boundary section.
    case pack
    /// The pack has no boundary section: the matcher runs without a province outline
    /// (no containment mask, extent from the graph bounds).
    case missing
    /// The pack's boundary flag is set but the section cannot be decoded: the matcher
    /// refuses to run (`ShapeMatchStatus.invalidPack`) instead of searching without an outline.
    case invalid(reason: String)
    /// The caller supplied the outline (or none) explicitly, for tools and tests.
    case explicit
}

/// Everything the matcher needs from a province: the routing graph and the
/// province outline (control polygon). Without an outline the matcher relies on
/// graph density only.
public struct ShapeMatchProvince: Sendable {
    public let graph: RoutingGraph
    public let boundary: ProvinceBoundary?
    /// Where `boundary` came from; the matcher reports it in `ShapeMatchDiagnostics`.
    public let boundarySource: BoundarySource
    /// Lazily built distance fields (used by `PlacementMethod.distanceField`).
    public let fields = DistanceFieldCache()

    /// Uses the control polygon stored in the pack; no external data
    /// needed. A pack without a boundary section gives `boundarySource == .missing`
    /// (matching proceeds without an outline); a pack whose boundary section is
    /// present but corrupt gives `.invalid(reason:)` and the matcher returns
    /// `.invalidPack`. Build the province once and reuse it: the boundary caches
    /// its raster mask.
    public init(graph: RoutingGraph) {
        self.graph = graph
        do {
            if let pack = try graph.readBoundary() {
                boundary = ProvinceBoundary(polygons: pack.control)
                boundarySource = .pack
            } else {
                boundary = nil
                boundarySource = .missing
            }
        } catch {
            boundary = nil
            boundarySource = .invalid(reason: "boundary section: \(error)")
        }
    }

    /// Explicit outline (`nil` = none), overriding the pack, for tools and tests.
    public init(graph: RoutingGraph, boundary: ProvinceBoundary?) {
        self.graph = graph
        self.boundary = boundary
        self.boundarySource = .explicit
    }
}

public enum ShapeMatchPhase: String, Sendable, CaseIterable {
    case preparing, placing, aligning, routing, selecting
    /// A further search after one that found no suitable route (`retryWithDistanceField`,
    /// `LengthControlConfig.retryUncorrected`): every callback of a retry has this phase.
    case widening
}

/// Progress callback payload. `fraction` is overall progress 0...1; it starts again from 0 when a search widens
/// (`ShapeMatchPhase.widening`), and runs over all retries from there.
public struct ShapeMatchProgress: Sendable, Equatable {
    public let phase: ShapeMatchPhase
    public let fraction: Double
    public var percent: Int { Int((fraction * 100).rounded()) }
}

public struct ShapePlacement: Sendable, Equatable {
    public let center: GeoPoint
    /// Scale variation (0.9 / 1.0 / 1.1 by default).
    public let scale: Double

    public init(center: GeoPoint, scale: Double) {
        self.center = center
        self.scale = scale
    }
}

public struct ShapeMatchResult: Sendable {
    /// 1 = best.
    public let rank: Int
    public let score: Double
    public let components: ShapeScoreComponents
    public let route: Route
    public let placement: ShapePlacement
    /// The placed shape sample points (same count as the normalized shape).
    public let placedShape: [GeoPoint]
    /// Graph nodes of the waypoints the route was built through.
    public let waypointNodes: [Int]
    /// Component (strong for bicycle, connected for foot) the whole route lies in.
    public let componentID: Int32
    /// Waypoints moved or skipped to avoid spurs.
    public let spurFixes: Int
}

public enum ShapeMatchNoRouteReason: Sendable, Equatable {
    /// No placement passed the province, density and fit filters.
    case noCandidatePlacements
    /// No placement had roads near enough to its outline.
    case noAlignedCandidates
    /// Every finalist failed to route.
    case routingFailed
    /// Routes exist but none reaches the minimum score.
    case belowMinimumScore(best: Double)
}

public enum ShapeMatchStatus: Sendable, Equatable {
    /// `count` routes (1...5) are returned.
    case found(count: Int)
    case noSuitableRoute(ShapeMatchNoRouteReason)
    /// The shape (at the smallest scale) does not fit into the province.
    case shapeTooLarge(requiredMeters: Double, availableMeters: Double)
    /// The pack is damaged (its boundary section cannot be decoded). Nothing was searched.
    case invalidPack(reason: String)

    /// Short English description (UI strings are localised elsewhere).
    public var summary: String {
        switch self {
        case let .found(count): return count == 1 ? "found 1 route" : "found \(count) routes"
        case .noSuitableRoute(.noCandidatePlacements): return "no suitable route: no place in this province can hold the shape"
        case .noSuitableRoute(.noAlignedCandidates): return "no suitable route: no roads follow the shape closely enough"
        case .noSuitableRoute(.routingFailed): return "no suitable route: routing failed for every candidate"
        case let .noSuitableRoute(.belowMinimumScore(best)):
            return String(format: "no suitable route: best candidate scores only %.0f", best)
        case .shapeTooLarge: return "shape too large for this province"
        case let .invalidPack(reason): return "invalid province pack: \(reason)"
        }
    }
}

public struct ShapeMatchTimings: Sendable, Equatable {
    public var prepareSeconds = 0.0
    public var placementSeconds = 0.0
    public var alignmentSeconds = 0.0
    public var routingSeconds = 0.0
    public var selectionSeconds = 0.0
    public var totalSeconds = 0.0
}

public struct ShapeMatchDiagnostics: Sendable, Equatable {
    public var timings = ShapeMatchTimings()
    public var workerCount = 0
    public var baseStepMeters = 0.0
    public var candidateCount = 0
    public var alignedCount = 0
    public var finalistCount = 0
    public var routedCount = 0
    /// Searches repeated because the one before returned no route (`retryWithDistanceField`,
    /// `LengthControlConfig.retryUncorrected`).
    public var retries = 0
    /// The estimated memory of the distance-field retry, when one was called for (0 otherwise).
    public var fieldRetryEstimateBytes = 0
    /// The distance-field retry was called for and left out because that estimate exceeds
    /// `ShapeMatchConfig.fieldRetryMemoryLimitBytes`.
    public var fieldRetrySkipped = false
    /// Finalists routed a second time at a corrected size (`LengthControlConfig.secondPass`).
    public var secondPassCount = 0
    public var scoredAboveMinimum = 0
    public var spurFixes = 0
    public var snapRadiusMeters = 0.0
    public var componentsConsidered = 0
    /// Where the province outline came from; `.missing` means the search ran without one.
    public var boundarySource = BoundarySource.explicit
}

public struct ShapeMatchOutcome: Sendable {
    public let status: ShapeMatchStatus
    /// Up to 5 results, best first.
    public let routes: [ShapeMatchResult]
    public let diagnostics: ShapeMatchDiagnostics
}

/// All matcher parameters, grouped by stage.
public struct ShapeMatchConfig: Sendable, Equatable {
    public var placement = PlacementConfig()
    public var alignment = AlignmentConfig()
    public var routing = ShapeRoutingConfig()
    public var scoring = ShapeScoreConfig()
    /// Hitting the requested route length (drawings; `forText` turns it off).
    public var length = LengthControlConfig.drawings
    /// When the lattice search returns no suitable route, search once more with the distance-field placement (`docs/SHAPE-MATCHING.md` §10),
    /// which sees every road at every ~50 m (drawings; `forText` turns it off).
    public var retryWithDistanceField = true
    /// The distance-field retry is left out when its estimated memory (`DistanceField.estimatedSearchBytes`) exceeds
    /// this. It skips large provinces (Ankara, Konya and others).
    public var fieldRetryMemoryLimitBytes = 400_000_000
    /// Results returned at most.
    public var resultLimit = 5
    /// Routes below this score are not returned.
    public var minimumScore = 35.0
    /// Two routes are near-duplicates when the shared edge length is at least
    /// this share of the shorter route …
    public var duplicateOverlap = 0.6
    /// … or when their placements are closer than this × shape size (same component).
    public var duplicateCenterFraction = 0.12
    /// Parallel workers (each with its own `RoutingWorkspace`).
    public var workerCount = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 16)

    public init() {}

    /// Without the length correction and the distance-field retry of drawings: the search of text mode.
    public var uncorrected: ShapeMatchConfig {
        var config = self
        config.length = LengthControlConfig()
        config.retryWithDistanceField = false
        return config
    }
}

// MARK: - Matcher

public struct ShapeMatcher: Sendable {
    public var config: ShapeMatchConfig

    public init(config: ShapeMatchConfig = ShapeMatchConfig()) {
        self.config = config
    }

    /// Finds up to `config.resultLimit` routes whose geometry follows `shape`.
    ///
    /// `rankingPenalty` (the legibility-aware order of text searches; `nil` for drawings) is subtracted from a routed candidate's score to
    /// order the candidates for the final selection; the returned `score` stays the plain score.
    ///
    /// Deterministic: the same inputs give the same output regardless of worker
    /// count or scheduling. Cancelling the surrounding `Task` throws
    /// `CancellationError`.
    public func match(
        shape: NormalizedShape,
        province: ShapeMatchProvince,
        profile: RoutingProfile,
        size: ShapeSizing,
        progress: (@Sendable (ShapeMatchProgress) -> Void)? = nil,
        rankingPenalty: (@Sendable (ShapeScoreComponents, ShapePlacement) -> Double)? = nil
    ) async throws -> ShapeMatchOutcome {
        let reporter = ProgressReporter(progress)
        let outcome = try await searchOnce(shape: shape, province: province, profile: profile, size: size,
                                           reporter: reporter, rankingPenalty: rankingPenalty)
        guard case .noSuitableRoute = outcome.status else {
            reporter.finish()
            return outcome
        }

        // Further attempts when no suitable route was found: first the distance-field placement (with the length
        // correction, if it fits in memory), then the search without any length correction.
        var retryConfigs: [ShapeMatchConfig] = []
        var estimate = 0, skippedField = false
        if config.retryWithDistanceField && config.placement.method == .lattice {
            var field = config
            field.placement.method = .distanceField
            estimate = Self.fieldSearchBytes(shape: shape, province: province, profile: profile, size: size, config: field)
            if estimate <= config.fieldRetryMemoryLimitBytes { retryConfigs.append(field) } else { skippedField = true }
        }
        if config.length.retryUncorrected && size.mode == .routeLength && config.length.corrects(profile.kind) {
            var plain = config
            plain.length = LengthControlConfig()
            retryConfigs.append(plain)
        }

        var spent = outcome.diagnostics.timings.totalSeconds
        func combined(_ result: ShapeMatchOutcome, retries: Int) -> ShapeMatchOutcome {
            var diagnostics = result.diagnostics
            diagnostics.retries = retries
            diagnostics.fieldRetryEstimateBytes = estimate
            diagnostics.fieldRetrySkipped = skippedField
            diagnostics.timings.totalSeconds = spent
            return ShapeMatchOutcome(status: result.status, routes: result.routes, diagnostics: diagnostics)
        }
        for (position, retry) in retryConfigs.enumerated() {
            try Task.checkCancellation()
            reporter.widen(attempt: position, of: retryConfigs.count)
            let again = try await ShapeMatcher(config: retry).searchOnce(shape: shape, province: province, profile: profile,
                                                                         size: size, reporter: reporter, rankingPenalty: rankingPenalty)
            spent += again.diagnostics.timings.totalSeconds
            if case .found = again.status {
                reporter.finish()
                return combined(again, retries: position + 1)
            }
        }
        // Nothing helped: the first attempt's reason stands.
        reporter.finish()
        return combined(outcome, retries: retryConfigs.count)
    }

    /// The smallest field radius class that covers the snap radius.
    private static func fieldRadius(snapRadius: Double, config: PlacementConfig) -> Double {
        config.fieldRadiusClasses.sorted().first { $0 >= snapRadius } ?? config.fieldRadiusClasses.max() ?? snapRadius
    }

    /// Estimated memory of a distance-field search of this request, computed before anything is built. It depends only on
    /// the request and the pack (never on what is cached), so the same search always takes the same path. It also drops
    /// every cached raster this search would not use (another profile or radius class), so that earlier searches do not
    /// add to the estimate.
    static func fieldSearchBytes(shape: NormalizedShape, province: ShapeMatchProvince, profile: RoutingProfile,
                                 size: ShapeSizing, config: ShapeMatchConfig) -> Int {
        let factor = size.mode == .routeLength ? config.length.detourFactor(for: profile.kind) : 1
        let meters = shape.metersPerUnit(for: size, scale: 1 / factor)
        let snapRadius = config.alignment.snapRadius(shapeSizeMeters: max(shape.width, shape.height) * meters)
        let radius = fieldRadius(snapRadius: snapRadius, config: config.placement)
        province.fields.discard(keeping: profile.kind, radius: radius, cellMeters: config.placement.fieldCellMeters)
        let strong = province.graph.strongComponents(for: profile)
        return DistanceField.estimatedSearchBytes(
            graph: province.graph, strong: strong,
            components: ShapeAligner.significantComponents(strong, config: config.alignment), radius: radius,
            cellMeters: config.placement.fieldCellMeters)
    }

    private func searchOnce(
        shape: NormalizedShape,
        province: ShapeMatchProvince,
        profile: RoutingProfile,
        size: ShapeSizing,
        reporter: ProgressReporter,
        rankingPenalty: (@Sendable (ShapeScoreComponents, ShapePlacement) -> Double)?
    ) async throws -> ShapeMatchOutcome {
        let clock = Stopwatch()
        let config = self.config
        let graph = province.graph
        let router = Router(graph: graph)
        var diagnostics = ShapeMatchDiagnostics()
        diagnostics.workerCount = config.workerCount
        diagnostics.boundarySource = province.boundarySource
        reporter.report(.preparing, 0)

        // Shape in metres (scale 1), centred; sizing includes connectors. With a detour factor (drawings; 1 for text, and
        // then these are the sizes asked for, to the bit) the shape is placed smaller than the route asked for.
        let lengthControl = size.mode == .routeLength ? config.length : LengthControlConfig()
        let detourFactor = lengthControl.detourFactor(for: profile.kind)
        let preScale = 1 / detourFactor
        let shapeMeters = shape.scaledPoints(sizing: size, scale: preScale)
        let totalLength = shape.totalLengthMeters(sizing: size, scale: preScale)
        let xs = shapeMeters.map(\.x), ys = shapeMeters.map(\.y)
        let shapeWidth = xs.max()! - xs.min()!, shapeHeight = ys.max()! - ys.min()!
        let shapeSize = max(shapeWidth, shapeHeight)
        func finish(_ status: ShapeMatchStatus, _ routes: [ShapeMatchResult] = []) -> ShapeMatchOutcome {
            diagnostics.timings.totalSeconds = clock.seconds
            return ShapeMatchOutcome(status: status, routes: routes, diagnostics: diagnostics)
        }

        // A damaged boundary section must not silently turn into an unbounded search.
        if case let .invalid(reason) = province.boundarySource {
            return finish(.invalidPack(reason: reason))
        }

        // Too large for the province?
        let bounds = province.boundary?.bounds ?? graph.bounds
        let centerLatitude = (bounds.minLatitude + bounds.maxLatitude) / 2
        let availableWidth = (bounds.maxLongitude - bounds.minLongitude)
            * LocalPlane.metersPerDegreeLatitude * cos(centerLatitude * .pi / 180)
        let availableHeight = (bounds.maxLatitude - bounds.minLatitude) * LocalPlane.metersPerDegreeLatitude
        let smallestScale = config.placement.scales.min() ?? 1
        if shapeWidth * smallestScale > availableWidth || shapeHeight * smallestScale > availableHeight {
            let required = shapeWidth * smallestScale > availableWidth ? shapeWidth * smallestScale : shapeHeight * smallestScale
            let available = shapeWidth * smallestScale > availableWidth ? availableWidth : availableHeight
            return finish(.shapeTooLarge(requiredMeters: required, availableMeters: available))
        }

        // Components for this profile (lazy, cached) and the density map.
        let strong = graph.strongComponents(for: profile)
        let components = ShapeAligner.significantComponents(strong, config: config.alignment)
        let snapRadius = config.alignment.snapRadius(shapeSizeMeters: shapeSize)
        diagnostics.snapRadiusMeters = snapRadius
        diagnostics.componentsConsidered = components.count
        let density = DensityMap(graph: graph)
        let tangents = ShapeAligner.tangents(of: shapeMeters, jumpSegments: shape.jumpSegments)
        diagnostics.timings.prepareSeconds = clock.lap()
        try Task.checkCancellation()

        // 2A + 2B: candidate placement and alignment score (parallel, no routing).
        reporter.report(.placing, 0)
        let mask = province.boundary?.safeMask(cellMeters: config.placement.boundaryCellMeters,
                                               marginMeters: config.placement.boundaryMarginMeters)
        var aligned: [AlignedCandidate] = []
        var refineConfig = config.alignment
        let alignProgress: PhaseProgress
        if config.placement.method == .distanceField {
            // Distance fields (lazy, cached in the province) and an exhaustive ~50 m search.
            let radius = Self.fieldRadius(snapRadius: snapRadius, config: config.placement)
            let fields = components.compactMap {
                province.fields.field(graph: graph, strong: strong, component: $0, radius: radius,
                                      cellMeters: config.placement.fieldCellMeters)
            }
            diagnostics.timings.placementSeconds = clock.lap()
            try Task.checkCancellation()
            let scales = config.placement.scales
            let bandsPerMap = max(1, config.workerCount * 4)
            alignProgress = PhaseProgress(reporter, phase: .aligning, from: 0.05, to: 0.35,
                                          total: fields.count * scales.count * bandsPerMap + config.alignment.refineCandidateCount)
            var valid = 0
            for field in fields {
                for scale in scales {
                    let found = try await FieldPlacer.minima(
                        field: field, shapeMeters: shapeMeters, tangents: tangents, scale: scale, snapRadius: snapRadius,
                        config: config.alignment, separationMeters: config.alignment.refineSeparationFraction * shapeSize,
                        workers: config.workerCount, onBand: { alignProgress.advance() })
                    aligned += found.candidates
                    valid += found.validPlacements
                    try Task.checkCancellation()
                }
            }
            if let mask {      // containment with margin for every sample, only for the minima
                aligned = aligned.filter { entry in
                    let plane = LocalPlane(origin: entry.candidate.center)
                    return shapeMeters.allSatisfy {
                        mask.isSafe(plane.geo(ShapePoint(x: $0.x * entry.candidate.scale, y: $0.y * entry.candidate.scale)))
                    }
                }
            }
            aligned = aligned.enumerated().map { index, entry in
                AlignedCandidate(candidate: PlacementCandidate(index: index, center: entry.candidate.center,
                                                               scale: entry.candidate.scale),
                                 componentID: entry.componentID, meanDistanceMeters: entry.meanDistanceMeters, misses: 0)
            }
            diagnostics.candidateCount = valid
            diagnostics.baseStepMeters = config.placement.fieldCellMeters
            refineConfig.refineInitialMeters = config.placement.fieldRefineMeters
            guard valid > 0 else { return finish(.noSuitableRoute(.noCandidatePlacements)) }
        } else {
            let generated = ShapePlacer.generate(shapeMeters: shapeMeters, graph: graph, density: density,
                                                 mask: mask, config: config.placement)
            let baseStep = generated.baseStepMeters
            let candidates = generated.candidates
            diagnostics.candidateCount = candidates.count
            diagnostics.baseStepMeters = baseStep
            diagnostics.timings.placementSeconds = clock.lap()
            guard !candidates.isEmpty else { return finish(.noSuitableRoute(.noCandidatePlacements)) }
            try Task.checkCancellation()
            alignProgress = PhaseProgress(reporter, phase: .aligning, from: 0.05, to: 0.35,
                                          total: candidates.count + config.alignment.refineCandidateCount)
            let alignedOptional: [AlignedCandidate?] = try await Self.parallelMap(
                count: candidates.count, workers: config.workerCount, makeState: { () -> Void in () },
                work: { _, index in
                    defer { alignProgress.advance() }
                    return ShapeAligner.align(candidates[index], shapeMeters: shapeMeters, tangents: tangents, graph: graph,
                                              strong: strong, components: components, snapRadius: snapRadius,
                                              config: config.alignment)
                })
            aligned = alignedOptional.compactMap { $0 }
        }
        diagnostics.alignedCount = aligned.count
        let alignmentConfig = refineConfig
        // Refine the best lattice candidates (hill-climb the centre), then pick the finalists.
        let toRefine = ShapeAligner.selectFinalists(
            aligned, separationMeters: config.alignment.refineSeparationFraction * shapeSize,
            count: config.alignment.refineCandidateCount)
        let refined: [AlignedCandidate] = try await Self.parallelMap(
            count: toRefine.count, workers: config.workerCount, makeState: { () -> Void in () },
            work: { _, index in
                defer { alignProgress.advance() }
                return ShapeAligner.refine(toRefine[index], shapeMeters: shapeMeters, tangents: tangents, graph: graph,
                                           strong: strong, mask: mask, snapRadius: snapRadius, config: alignmentConfig)
            })
        let finalists = ShapeAligner.selectFinalists(
            refined, separationMeters: config.alignment.separationFraction * shapeSize,
            count: config.alignment.finalistCount)
        diagnostics.timings.alignmentSeconds = clock.lap()
        diagnostics.finalistCount = finalists.count
        guard !finalists.isEmpty else { return finish(.noSuitableRoute(.noAlignedCandidates)) }
        try Task.checkCancellation()

        // 2C + 2D: routing and scoring (parallel; one workspace per worker).
        let targetMeters = lengthControl.needsDisplayLength ? size.targetMeters : nil
        let routeProgress = PhaseProgress(reporter, phase: .routing, from: 0.35,
                                          to: lengthControl.secondPass == nil ? 0.95 : 0.75, total: finalists.count)
        let routeCandidate: @Sendable (AlignedCandidate, Int, RoutingWorkspace) -> ScoredCandidate? = { aligned, index, workspace in
            Self.routeAndScore(aligned, index: index, shape: shape, shapeMeters: shapeMeters, tangents: tangents,
                               totalLength: totalLength, snapRadius: snapRadius, router: router,
                               strong: strong, profile: profile, workspace: workspace, config: config,
                               rankingPenalty: rankingPenalty, targetMeters: targetMeters,
                               length: lengthControl)
        }
        let scored: [ScoredCandidate?] = try await Self.parallelMap(
            count: finalists.count, workers: min(config.workerCount, finalists.count),
            makeState: { router.makeWorkspace() },
            work: { workspace, index in
                defer { routeProgress.advance() }
                return routeCandidate(finalists[index], index, workspace)
            })
        var routed = scored.compactMap { $0 }
        diagnostics.routedCount = routed.count
        diagnostics.spurFixes = routed.reduce(0) { $0 + $1.routed.spurFixes }
        // Length correction: route the best candidates again at a size corrected by their displayed length.
        if let pass = lengthControl.secondPass, !routed.isEmpty {
            try Task.checkCancellation()
            let again = Array(routed.sorted { $0.shapeRank != $1.shapeRank ? $0.shapeRank > $1.shapeRank : $0.index < $1.index }
                .filter { $0.lengthRatio > 0 && abs($0.lengthRatio - 1) > pass.tolerance }
                .prefix(pass.maximumCandidates))
            let secondProgress = PhaseProgress(reporter, phase: .routing, from: 0.75, to: 0.95, total: again.count)
            var refinement = alignmentConfig
            refinement.refineInitialMeters = min(refinement.refineInitialMeters, 62.5)
            let refineAgain = refinement
            let rescored: [ScoredCandidate?] = try await Self.parallelMap(
                count: again.count, workers: min(config.workerCount, max(again.count, 1)),
                makeState: { router.makeWorkspace() },
                work: { workspace, position in
                    defer { secondProgress.advance() }
                    let first = again[position]
                    let factor = min(max(1 / first.lengthRatio, pass.minimumFactor), pass.maximumFactor)
                    let old = first.aligned.candidate
                    let candidate = PlacementCandidate(index: old.index, center: old.center, scale: old.scale * factor)
                    let plane = LocalPlane(origin: candidate.center)
                    if let mask, !shapeMeters.allSatisfy({
                        mask.isSafe(plane.geo(ShapePoint(x: $0.x * candidate.scale, y: $0.y * candidate.scale)))
                    }) { return nil }
                    var moved = AlignedCandidate(candidate: candidate, componentID: first.aligned.componentID,
                                                 meanDistanceMeters: first.aligned.meanDistanceMeters,
                                                 misses: first.aligned.misses)
                    if pass.refine {
                        if let start = ShapeAligner.align(candidate, shapeMeters: shapeMeters, tangents: tangents, graph: graph,
                                                          strong: strong, components: [first.aligned.componentID],
                                                          snapRadius: snapRadius, config: refineAgain) {
                            moved = ShapeAligner.refine(start, shapeMeters: shapeMeters, tangents: tangents, graph: graph,
                                                        strong: strong, mask: mask, snapRadius: snapRadius, config: refineAgain)
                        }
                    }
                    // Ties in the final order go to the first pass, then to the order of the second.
                    return routeCandidate(moved, finalists.count + position, workspace)
                })
            diagnostics.secondPassCount = again.count
            let replaced = pass.keepFirstPass ? [] : Set(zip(again, rescored).filter { $0.1 != nil }.map { $0.0.index })
            routed = routed.filter { !replaced.contains($0.index) } + rescored.compactMap { $0 }
            diagnostics.spurFixes += rescored.compactMap { $0 }.reduce(0) { $0 + $1.routed.spurFixes }
        }
        diagnostics.timings.routingSeconds = clock.lap()
        guard !routed.isEmpty else { return finish(.noSuitableRoute(.routingFailed)) }
        try Task.checkCancellation()

        // 2E: selection and de-duplication.
        reporter.report(.selecting, 0)
        let ranked = routed.sorted { $0.rankScore != $1.rankScore ? $0.rankScore > $1.rankScore : $0.index < $1.index }
        let acceptable = ranked.filter { $0.components.score >= config.minimumScore }
        diagnostics.scoredAboveMinimum = acceptable.count
        var kept: [ScoredCandidate] = []
        for entry in acceptable {
            if kept.count == config.resultLimit { break }
            if !kept.contains(where: { Self.isDuplicate(entry, $0, graph: graph, shapeSize: shapeSize, config: config) }) {
                kept.append(entry)
            }
        }
        diagnostics.timings.selectionSeconds = clock.lap()
        guard !kept.isEmpty else {
            return finish(.noSuitableRoute(.belowMinimumScore(best: ranked.map(\.components.score).max()!)))
        }
        let results = kept.enumerated().map { rank, entry in
            ShapeMatchResult(rank: rank + 1, score: entry.components.score, components: entry.components,
                             route: entry.routed.route,
                             placement: ShapePlacement(center: entry.aligned.candidate.center, scale: entry.aligned.candidate.scale),
                             placedShape: entry.placed, waypointNodes: entry.routed.waypoints.map(\.node),
                             componentID: entry.aligned.componentID, spurFixes: entry.routed.spurFixes)
        }
        return finish(.found(count: results.count), results)
    }

    // MARK: - Per-candidate work

    struct ScoredCandidate: Sendable {
        let index: Int
        let aligned: AlignedCandidate
        let placed: [GeoPoint]
        let routed: RoutedShape
        let components: ShapeScoreComponents
        /// Edge IDs used (undirected) for the duplicate test.
        let edgeSet: Set<Int32>
        /// What the final selection orders by: the score, less the ranking penalty (text) and the length penalty
        /// (drawings).
        let rankScore: Double
        /// Displayed / requested route length; 0 when no length control asked for it.
        var lengthRatio = 0.0
        /// `rankScore` without the length penalty: which candidates the second pass takes.
        var shapeRank = 0.0
    }

    static func routeAndScore(
        _ aligned: AlignedCandidate,
        index: Int,
        shape: NormalizedShape,
        shapeMeters: [ShapePoint],
        tangents: [ShapePoint?],
        totalLength: Double,
        snapRadius: Double,
        router: Router,
        strong: StrongComponents,
        profile: RoutingProfile,
        workspace: RoutingWorkspace,
        config: ShapeMatchConfig,
        rankingPenalty: (@Sendable (ShapeScoreComponents, ShapePlacement) -> Double)? = nil,
        targetMeters: Double? = nil,
        length: LengthControlConfig = LengthControlConfig()
    ) -> ScoredCandidate? {
        let candidate = aligned.candidate
        let plane = LocalPlane(origin: candidate.center)
        let scaled = shapeMeters.map { ShapePoint(x: $0.x * candidate.scale, y: $0.y * candidate.scale) }
        let placed = scaled.map(plane.geo)
        guard let routed = ShapeRouter.route(
            shape: shape, placed: placed, totalLengthMeters: totalLength * candidate.scale,
            componentID: aligned.componentID, strong: strong, router: router, profile: profile,
            workspace: workspace, snapRadius: snapRadius, tangents: tangents, config: config.routing) else { return nil }
        let components = ShapeScorer.score(routed: routed, shape: shape, shapeMeters: scaled, plane: plane,
                                           config: config.scoring)
        let shapePenalty = rankingPenalty?(components, ShapePlacement(center: candidate.center, scale: candidate.scale)) ?? 0
        let lengthRatio = targetMeters.map { router.graph.displayLengthMeters(of: routed.route) / $0 } ?? 0
        let penalty = shapePenalty + length.rankingPenalty(ratio: lengthRatio)
        return ScoredCandidate(index: index, aligned: aligned, placed: placed, routed: routed, components: components,
                               edgeSet: Set(routed.route.edges.map { Int32($0.edgeID) }),
                               rankScore: penalty == 0 ? components.score : components.score - penalty,
                               lengthRatio: lengthRatio,
                               shapeRank: shapePenalty == 0 ? components.score : components.score - shapePenalty)
    }

    /// Near-duplicate: large shared edge length, or placements very close in the same component.
    static func isDuplicate(_ a: ScoredCandidate, _ b: ScoredCandidate, graph: RoutingGraph, shapeSize: Double,
                            config: ShapeMatchConfig) -> Bool {
        var shared = 0.0, lengthA = 0.0, lengthB = 0.0
        for edge in a.edgeSet {
            let length = graph.edgeLength(at: Int(edge))
            lengthA += length
            if b.edgeSet.contains(edge) { shared += length }
        }
        for edge in b.edgeSet { lengthB += graph.edgeLength(at: Int(edge)) }
        let shorter = min(lengthA, lengthB)
        if shorter > 0, shared / shorter >= config.duplicateOverlap { return true }
        if a.aligned.componentID == b.aligned.componentID {
            let plane = LocalPlane(origin: a.aligned.candidate.center)
            let distance = plane.point(b.aligned.candidate.center).distance(to: ShapePoint(x: 0, y: 0))
            if distance < config.duplicateCenterFraction * shapeSize { return true }
        }
        return false
    }

    // MARK: - Concurrency helper

    /// Runs `work(state, index)` for `0..<count` on `workers` child tasks (index
    /// `w, w + workers, …` goes to worker `w`). `makeState` runs inside each
    /// child task, so non-Sendable per-worker state (a `RoutingWorkspace`) never
    /// crosses tasks. Results are placed by index, so output order does not
    /// depend on scheduling. Throws `CancellationError` when the task is cancelled.
    static func parallelMap<State, Output: Sendable>(
        count: Int,
        workers: Int,
        makeState: @escaping @Sendable () -> State,
        work: @escaping @Sendable (inout State, Int) -> Output
    ) async throws -> [Output] {
        let workerCount = max(1, min(workers, count))
        return try await withThrowingTaskGroup(of: [(Int, Output)].self) { group in
            for worker in 0..<workerCount {
                group.addTask {
                    var state = makeState()
                    var results: [(Int, Output)] = []
                    var index = worker
                    while index < count {
                        try Task.checkCancellation()
                        results.append((index, work(&state, index)))
                        index += workerCount
                    }
                    return results
                }
            }
            var ordered: [Output?] = Array(repeating: nil, count: count)
            for try await batch in group { for (index, value) in batch { ordered[index] = value } }
            return ordered.map { $0! }
        }
    }
}

// MARK: - Progress and timing helpers

private final class Stopwatch: @unchecked Sendable {
    private var start = DispatchTime.now().uptimeNanoseconds
    private var lapStart = DispatchTime.now().uptimeNanoseconds
    var seconds: Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
    func lap() -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        defer { lapStart = now }
        return Double(now - lapStart) / 1e9
    }
}

/// Serialises progress callbacks: they are delivered one at a time with strictly
/// increasing percentages (repeats and late out-of-order updates are dropped). Once
/// a search widens, the percentages start again from 0 under the `.widening` phase.
private final class ProgressReporter: @unchecked Sendable {
    private let callback: (@Sendable (ShapeMatchProgress) -> Void)?
    private let lock = NSLock()
    private var lastPercent = -1
    /// The share of the bar the running retry fills; `nil` before the search widens.
    private var stretch: (offset: Double, share: Double)?

    init(_ callback: (@Sendable (ShapeMatchProgress) -> Void)?) { self.callback = callback }

    func report(_ phase: ShapeMatchPhase, _ fraction: Double) {
        lock.lock()
        defer { lock.unlock() }
        let clamped = min(max(fraction, 0), 1)
        if let stretch { send(.widening, stretch.offset + stretch.share * clamped) } else { send(phase, clamped) }
    }

    /// Retry `attempt` (0-based) of `count` begins.
    func widen(attempt: Int, of count: Int) {
        lock.lock()
        defer { lock.unlock() }
        if stretch == nil { lastPercent = -1 }
        let offset = Double(attempt) / Double(count)
        stretch = (offset, 1 / Double(count))
        send(.widening, offset)
    }

    /// The whole search, retries included, is over: 100 %.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        send(stretch == nil ? .selecting : .widening, 1)
    }

    private func send(_ phase: ShapeMatchPhase, _ fraction: Double) {
        let percent = Int((fraction * 100).rounded())
        guard let callback, percent > lastPercent else { return }
        lastPercent = percent
        callback(ShapeMatchProgress(phase: phase, fraction: fraction))
    }
}

/// Counts finished items of one phase and maps them onto the overall fraction.
private final class PhaseProgress: @unchecked Sendable {
    private let reporter: ProgressReporter
    private let phase: ShapeMatchPhase
    private let total: Int
    private let from: Double
    private let to: Double
    private let lock = NSLock()
    private var done = 0

    init(_ reporter: ProgressReporter, phase: ShapeMatchPhase, from: Double, to: Double, total: Int) {
        self.reporter = reporter; self.phase = phase; self.total = max(total, 1); self.from = from; self.to = to
        reporter.report(phase, from)
    }

    func advance() {
        lock.lock(); done += 1; let value = done; lock.unlock()
        reporter.report(phase, from + (to - from) * Double(value) / Double(total))
    }
}
