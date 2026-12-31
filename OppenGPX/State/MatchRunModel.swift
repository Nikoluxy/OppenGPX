import Foundation
import Observation

public enum MatchRunPhase: String, CaseIterable, Sendable {
    case loadingPack, preparing, placing, aligning, routing, selecting
    /// A further search, after one that found no suitable route (drawings).
    case widening

    public var catalogKey: String { "phase." + rawValue }

    init(_ phase: ShapeMatchPhase) {
        switch phase {
        case .preparing: self = .preparing
        case .placing: self = .placing
        case .aligning: self = .aligning
        case .routing: self = .routing
        case .selecting: self = .selecting
        case .widening: self = .widening
        }
    }
}

public enum MatchRunState: Equatable, Sendable {
    case idle
    /// Loading and verifying the province pack (first search in a province; instant when cached).
    case loadingPack
    case matching(phase: MatchRunPhase, fraction: Double)
    case finished
    /// The province could not be loaded (missing, damaged or unverifiable pack) or the search failed.
    case failed(DataProblem)
}

/// One update from the matcher task to the main-actor model.
enum MatchRunUpdate: Sendable {
    case packLoaded
    case progress(ShapeMatchProgress)
}

enum MatchExecutor {
    /// The matcher a request is searched with: text requests use the text settings (`ShapeMatchConfig.forText`:
    /// denser waypoints and the connector detour cap), drawings the given matcher unchanged.
    static func matcher(for request: MatchRequest, base: ShapeMatcher) -> ShapeMatcher {
        request.text == nil ? base : ShapeMatcher(config: base.config.forText)
    }

    /// The legibility-aware final order of a text search (`nil` for drawings).
    static func rankingPenalty(for request: MatchRequest) -> (@Sendable (ShapeScoreComponents, ShapePlacement) -> Double)? {
        request.text.map { TextLegibility.defaultRankingPenalty(for: $0.shape, letterHeightMeters: $0.letterHeightMeters) }
    }

    /// Loads the province (cached) and runs the matcher. `@concurrent`: never on the main actor, whatever the
    /// caller's isolation. Cancelling the surrounding task throws `CancellationError`; every other failure is a
    /// `DataProblem` naming the file involved.
    @concurrent
    static func run(cache: ProvinceCache, matcher: ShapeMatcher, request: MatchRequest,
                    onUpdate: @escaping @Sendable (MatchRunUpdate) -> Void) async throws -> (outcome: ShapeMatchOutcome, packFileName: String, graph: RoutingGraph) {
        let province: LoadedProvince
        do {
            province = try await cache.province(for: request.provinceCode)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw DataProblem(error: error, fileName: await cache.packFileName(for: request.provinceCode))
        }
        try Task.checkCancellation()
        onUpdate(.packLoaded)
        do {
            let outcome = try await Self.matcher(for: request, base: matcher).match(shape: request.shape, province: province.matchProvince,
                                                  profile: request.activity.profile, size: request.sizing,
                                                  progress: { onUpdate(.progress($0)) },
                                                  rankingPenalty: Self.rankingPenalty(for: request))
            return (outcome, province.entry.file, province.graph)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw DataProblem(error: error, fileName: province.entry.file)
        }
    }
}

/// One matching run at a time: progress, cancellation and the results. The matcher and the pack loading run off
/// the main thread; this model only receives updates.
@MainActor
@Observable
public final class MatchRunModel {
    public private(set) var state: MatchRunState = .idle
    public private(set) var request: MatchRequest?
    public private(set) var results: MatchResults?
    public private(set) var startedAt: Date?

    @ObservationIgnored private let cache: ProvinceCache
    @ObservationIgnored private let matcher: ShapeMatcher
    /// Called on the main actor when a run finishes with results (also "no route" outcomes).
    @ObservationIgnored public var onFinished: ((MatchResults) -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var runID = 0

    public init(cache: ProvinceCache, matcher: ShapeMatcher = ShapeMatcher()) {
        self.cache = cache
        self.matcher = matcher
    }

    public var isRunning: Bool {
        switch state {
        case .loadingPack, .matching: return true
        case .idle, .finished, .failed: return false
        }
    }

    /// True when a finished run exists for exactly this request.
    public func hasResults(for candidate: MatchRequest) -> Bool {
        results != nil && request == candidate && state == .finished
    }

    /// Starts a run (cancelling a running one). Progress is reported through `state`.
    public func start(_ newRequest: MatchRequest) {
        task?.cancel()
        runID += 1
        let id = runID
        request = newRequest
        results = nil
        startedAt = Date()
        state = .loadingPack
        let cache = cache, matcher = matcher
        // Progress arrives on worker threads; each update hops to the main actor.
        let relay: @Sendable (MatchRunUpdate) -> Void = { [weak self] update in
            Task { @MainActor in self?.receive(update, runID: id) }
        }
        task = Task { [weak self] in
            do {
                let run = try await MatchExecutor.run(cache: cache, matcher: matcher, request: newRequest, onUpdate: relay)
                self?.finish(run.outcome, packFileName: run.packFileName, graph: run.graph, request: newRequest, runID: id)
            } catch is CancellationError {
                // cancel() already reset the state
            } catch {
                self?.fail(error, runID: id)
            }
        }
    }

    /// Cancels the run and forgets it (the UI returns to the drawing, which is untouched).
    public func cancel() {
        task?.cancel()
        runID += 1
        switch state {
        case .idle, .finished: break
        case .loadingPack, .matching, .failed: reset()
        }
    }

    /// Forgets request and results (a new drawing or province makes them meaningless).
    public func reset() {
        task?.cancel()
        runID += 1
        state = .idle
        request = nil
        results = nil
        startedAt = nil
    }

    /// Waits until the current task has ended (used by tests after `cancel()` or `start(_:)`).
    public func waitForCompletion() async {
        await task?.value
    }

    private func receive(_ update: MatchRunUpdate, runID id: Int) {
        guard id == runID, isRunning else { return }
        switch update {
        case .packLoaded:
            if case .loadingPack = state { state = .matching(phase: .preparing, fraction: 0) }
        case let .progress(progress):
            let phase = MatchRunPhase(progress.phase)
            // Updates hop to the main actor one by one and may arrive out of order: progress never goes back, except
            // once, when the search widens and the bar starts again.
            if case let .matching(shown, current) = state {
                let widening = phase == .widening, widened = shown == .widening
                if widened && !widening { return }
                if widened == widening && progress.fraction < current { return }
            }
            state = .matching(phase: phase, fraction: progress.fraction)
        }
    }

    private func finish(_ outcome: ShapeMatchOutcome, packFileName: String, graph: RoutingGraph, request: MatchRequest, runID id: Int) {
        guard id == runID else { return }
        let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? outcome.diagnostics.timings.totalSeconds
        let finished = MatchResults(request: request, outcome: outcome, elapsedSeconds: elapsed, packFileName: packFileName, graph: graph)
        results = finished
        state = .finished
        onFinished?(finished)
    }

    private func fail(_ error: Error, runID id: Int) {
        guard id == runID else { return }
        state = .failed(DataProblem(error: error, fileName: nil))
    }
}
