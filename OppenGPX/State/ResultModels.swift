import Foundation

/// How well a route follows the drawing, as shown to the user instead of the raw 0-100 score.
public enum QualityBand: String, CaseIterable, Sendable {
    case veryGood, good, rough

    /// Score >= 70 very good, 55..<70 good, 35..<55 rough, below 35 no band (the matcher does not return those).
    public init?(score: Double) {
        if score >= 70 { self = .veryGood } else if score >= 55 { self = .good } else if score >= 35 { self = .rough } else { return nil }
    }

    public var catalogKey: String {
        switch self {
        case .veryGood: return "quality.veryGood"
        case .good: return "quality.good"
        case .rough: return "quality.rough"
        }
    }
}

/// Estimated travel speed per activity (defaults: run 6:00/km, walk 12:00/km, ride 20 km/h; configurable in the settings).
public struct ActivityPace: Equatable, Sendable {
    public var runningSecondsPerKilometer = 360.0
    public var walkingSecondsPerKilometer = 720.0
    public var cyclingKilometersPerHour = 20.0

    public init() {}

    public init(runningSecondsPerKilometer: Double, walkingSecondsPerKilometer: Double, cyclingKilometersPerHour: Double) {
        self.runningSecondsPerKilometer = runningSecondsPerKilometer
        self.walkingSecondsPerKilometer = walkingSecondsPerKilometer
        self.cyclingKilometersPerHour = cyclingKilometersPerHour
    }

    /// Estimated duration in seconds for `lengthMeters` travelled with `activity`.
    public func seconds(for activity: RoutingActivity, lengthMeters: Double) -> Double {
        let kilometers = lengthMeters / 1_000
        switch activity {
        case .running: return kilometers * runningSecondsPerKilometer
        case .walking: return kilometers * walkingSecondsPerKilometer
        case .cycling: return cyclingKilometersPerHour > 0 ? kilometers / cyclingKilometersPerHour * 3_600 : 0
        }
    }
}

public enum DurationFormatting {
    /// "52 dk" under an hour, "1 sa 12 dk" above; rounded to whole minutes (at least 1 minute).
    public static func message(seconds: Double) -> UIMessage {
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return UIMessage("duration.minutes", arguments: [.count(minutes)]) }
        return UIMessage("duration.hoursMinutes", arguments: [.count(minutes / 60), .count(minutes % 60)])
    }
}

/// The text behind a Write mode search.
public struct TextRequest: Equatable, Sendable {
    public let shape: TextShape
    /// Nominal letter height of the search (the placed height also has the matcher's scale variation).
    public let letterHeightMeters: Double

    public init(shape: TextShape, letterHeightMeters: Double) {
        self.shape = shape
        self.letterHeightMeters = letterHeightMeters
    }
}

/// What the matcher is asked to do: shape, province, activity and size. Equatable so finished results can be
/// reused when nothing changed.
public struct MatchRequest: Equatable, Sendable {
    public let provinceCode: String
    public let provinceName: String
    public let shape: NormalizedShape
    public let activity: RoutingActivity
    public let sizing: ShapeSizing
    /// The drawn strokes (board coordinates) the shape came from, for the summary thumbnails (empty for text).
    public let strokes: [[ShapePoint]]
    /// Set for a Write mode search (the shape is then `text.shape.shape`).
    public let text: TextRequest?

    public init(provinceCode: String, provinceName: String, shape: NormalizedShape, activity: RoutingActivity,
                sizing: ShapeSizing, strokes: [[ShapePoint]], text: TextRequest? = nil) {
        self.provinceCode = provinceCode
        self.provinceName = provinceName
        self.shape = shape
        self.activity = activity
        self.sizing = sizing
        self.strokes = strokes
        self.text = text
    }
}

/// One result card: the route and the numbers behind its quality band.
public struct RouteResultItem: Identifiable, Sendable {
    public let rank: Int
    public let score: Double
    public let band: QualityBand?
    /// Length of the route as drawn and exported: measured along the display geometry of its edges (`route`) when the pack has it,
    /// else the sum of the stored edge lengths (`routingLengthMeters`).
    public let lengthMeters: Double
    /// The route as the map draws it, the start marker sits on it and the GPX file exports it: the **display geometry** (3 m) of the
    /// route's edges when the pack has it, else the routing polyline (`matchedRoute`).
    public let route: [GeoPoint]
    /// The edges the router travelled, in order (ids into the province pack): what `route` is made of.
    public let routeEdges: [RouteEdge]
    /// The routing polyline (25 m geometry) the matcher scored: scoring, legibility and the choice of routes are based on it, never on `route`.
    public let matchedRoute: [GeoPoint]
    /// Sum of the stored edge lengths of the routing geometry (what the matcher measured).
    public let routingLengthMeters: Double
    public let placedShape: [GeoPoint]
    public let components: ShapeScoreComponents
    public let spurFixes: Int
    /// Route and placed shape in plane metres for the card's mini preview.
    public let preview: RoutePreview
    public let activity: RoutingActivity
    /// A result of a Write mode search.
    public let isText: Bool
    /// The route length asked for (km), shown next to the route's own length; `nil` when no length was asked for.
    public let requestedKm: Double?
    /// Text searches only: each letter's own deviation.
    public let letters: [LetterLegibility]

    public var flaggedLetters: [LetterLegibility] { letters.filter(\.exceedsLimits) }

    public var id: Int { rank }
    public var lengthKilometers: Double { lengthMeters / 1_000 }

    /// Estimated duration in seconds for this route's length with `activity` at `pace` (read live, so a changed pace in the
    /// settings shows at once).
    public func duration(for activity: RoutingActivity, pace: ActivityPace) -> Double {
        pace.seconds(for: activity, lengthMeters: lengthMeters)
    }

    /// The route polyline along the display geometry of `route`'s edges (travel direction, joints not repeated); nil for a route without edges.
    public static func displayRoute(of route: Route, in graph: RoutingGraph) -> [GeoPoint]? {
        guard !route.edges.isEmpty else { return nil }
        var points: [GeoPoint] = []
        for (position, edge) in route.edges.enumerated() {
            graph.appendDisplayGeometry(ofEdge: edge.edgeID, forward: edge.forward, skipFirst: position > 0, to: &points)
        }
        return points
    }

    /// Length of a polyline in metres (haversine).
    public static func length(of points: [GeoPoint]) -> Double {
        zip(points, points.dropFirst()).reduce(into: 0.0) { $0 += GeoMath.haversineMeters($1.0, $1.1) }
    }

    /// `graph` is the pack the route was found in; with it the route is drawn, measured and exported along its display geometry. Without it
    /// (tests that build results by hand) the route is the matcher's routing polyline.
    public init(result: ShapeMatchResult, activity: RoutingActivity, text: TextRequest? = nil, requestedKm: Double? = nil,
                graph: RoutingGraph? = nil) {
        isText = text != nil
        self.requestedKm = requestedKm
        letters = text.map {
            TextLegibility.letters(of: $0.shape, result: result, letterHeightMeters: $0.letterHeightMeters)
        } ?? []
        rank = result.rank
        score = result.score
        band = QualityBand(score: result.score)
        routingLengthMeters = result.route.lengthMeters
        matchedRoute = result.route.points
        routeEdges = result.route.edges
        let display = graph.flatMap { Self.displayRoute(of: result.route, in: $0) }
        route = display ?? result.route.points
        lengthMeters = display.map(Self.length(of:)) ?? result.route.lengthMeters
        placedShape = result.placedShape
        components = result.components
        spurFixes = result.spurFixes
        preview = RoutePreview(route: result.route.points, shape: result.placedShape)
        self.activity = activity
    }
}

/// Everything the results screen shows for one finished run.
public struct MatchResults: Sendable {
    public let request: MatchRequest
    public let status: ShapeMatchStatus
    /// Up to 5 results, best first.
    public let items: [RouteResultItem]
    public let diagnostics: ShapeMatchDiagnostics
    public let elapsedSeconds: Double

    /// The pack searched, for the error screen of a damaged pack.
    public let packFileName: String?

    /// `graph`: the pack the search ran in (see `RouteResultItem.init`).
    public init(request: MatchRequest, outcome: ShapeMatchOutcome, elapsedSeconds: Double, packFileName: String? = nil, graph: RoutingGraph? = nil) {
        self.packFileName = packFileName
        self.request = request
        status = outcome.status
        // Best first in the matcher's order (its `rank`). That is not always the order of the score: a drawing's order also
        // penalises a wrong length and a text's order is legibility-aware, so the order must not
        // be re-derived from the score.
        items = outcome.routes
            .sorted { $0.rank < $1.rank }
            .prefix(5)
            .map { RouteResultItem(result: $0, activity: request.activity, text: request.text, requestedKm: request.sizing.mode == .routeLength ? request.sizing.targetKm : nil, graph: graph) }
        diagnostics = outcome.diagnostics
        self.elapsedSeconds = elapsedSeconds
    }

    /// The headline message for the status ("3 rota bulundu", "no suitable route", "shape too large", ...).
    public var statusMessage: UIMessage { UIMessages.message(for: status, isText: isText) }

    /// A text (Write mode) search, whose results get their own ranking note and the text wording for "no route".
    public var isText: Bool { request.text != nil }

    /// The catalog key of the line above the result cards, or `nil`. A text always has its note. A drawing has one only when
    /// the order is not plain score order, i.e. some card scores higher than the one above it (the length penalty).
    public var rankingNoteKey: String? {
        if isText { return "results.text.rankingNote" }
        let scores = items.map(\.score)
        return zip(scores, scores.dropFirst()).contains { $0.0 < $0.1 } ? "results.drawing.rankingNote" : nil
    }

    /// The suggestion list of the no-route screen: an SF Symbol name and a catalog key each. A drawing is told to change the
    /// size or simplify the drawing; a word to use smaller letters or a shorter word. Both may try another province.
    public var suggestions: [(symbol: String, key: String)] {
        isText
            ? [("textformat.size.smaller", "results.suggestion.text.size"), ("textformat.abc", "results.suggestion.text.shorter"),
               ("map", "results.suggestion.province")]
            : [("slider.horizontal.3", "results.suggestion.size"), ("scribble", "results.suggestion.simplify"),
               ("map", "results.suggestion.province")]
    }

    /// The damaged pack, if that is the status (the matcher's reason is developer text).
    public var packProblem: DataProblem? {
        if case let .invalidPack(reason) = status {
            return DataProblem(kind: .damaged, fileName: packFileName, developerDetail: reason)
        }
        return nil
    }

    /// Bicycle searches on a sparse network: shown when the activity is cycling and the search found nothing suitable
    /// or only weak routes (best score below the "good" band).
    public var showsSparseBicycleWarning: Bool {
        guard request.activity == .cycling else { return false }
        switch status {
        case .noSuitableRoute: return true
        // The best score among the routes, not the first card's: for a text the first card is the legibility-aware winner,
        // which can score a little less than a later one.
        case .found: return (items.map(\.score).max() ?? 0) < 55
        case .shapeTooLarge, .invalidPack: return false
        }
    }

    /// No-route outcomes get the suggestion list (drawing: change the size, simplify, another province; text: smaller letters, a shorter word, another province).
    public var showsSuggestions: Bool {
        if case .noSuitableRoute = status { return true }
        return false
    }
}
