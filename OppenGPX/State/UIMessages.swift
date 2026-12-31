import Foundation

/// A value substituted into a message: `{0}`, `{1}` ... in the catalog string.
public enum UIMessageArgument: Equatable, Sendable {
    case count(Int)
    case kilometers(Double)
    /// A ratio shown with two decimals ("1,05").
    case ratio(Double)
    /// A speed in km/h with at most one decimal ("20", "22,5").
    case speed(Double)
    /// A fraction shown as a whole percentage ("%12" / "12%").
    case percent(Double)
    /// Text taken over as it is (typed characters, letters of the user's text).
    case text(String)
}

/// A user-facing message: a String Catalog key, optional detail key and arguments (placeholders
/// `{0}`, `{1}` in the catalog value, formatted for the UI locale). Developer text such as
/// `ShapeMatchStatus.summary` is never shown in the UI; every status and error maps to catalog keys here.
public struct UIMessage: Equatable, Sendable {
    public let key: String
    public let detailKey: String?
    public let arguments: [UIMessageArgument]

    public init(_ key: String, detail: String? = nil, arguments: [UIMessageArgument] = []) {
        self.key = key
        self.detailKey = detail
        self.arguments = arguments
    }

    /// Every key this message refers to.
    public var keys: [String] { [key] + (detailKey.map { [$0] } ?? []) }
}

public enum UIMessages {
    /// One sample per `ShapeMatchStatus` case (and per `noSuitableRoute` reason). Keep it next to the switch in
    /// `message(for:)`: the tests map every sample and check the catalog. A new case must be added here too.
    public static let sampleStatuses: [ShapeMatchStatus] = [
        .found(count: 1), .found(count: 3),
        .noSuitableRoute(.noCandidatePlacements), .noSuitableRoute(.noAlignedCandidates),
        .noSuitableRoute(.routingFailed), .noSuitableRoute(.belowMinimumScore(best: 30)),
        .shapeTooLarge(requiredMeters: 12_000, availableMeters: 8_000),
        .invalidPack(reason: "boundary section: broken"),
    ]

    /// One sample per `ShapeError` case.
    public static let sampleShapeErrors: [ShapeError] = [
        .emptyDrawing, .invalidPoint, .tooFewPoints(found: 2, required: 3), .degenerateSize(size: 0.01, minimum: 0.02),
        .tooManyStrokes(count: 70, maximum: 48), .invalidOptions("x"), .targetOutOfRange(99),
    ]

    /// One sample per `TextShapeError` case.
    public static let sampleTextErrors: [TextShapeError] = [
        .emptyText, .unsupportedCharacters(["?", "ß"]), .tooLong(count: 12, maximum: 10), .invalidOptions("x"),
        .totalOutOfRange(totalKm: 31), .letterHeightTooSmall(meters: 300, minimum: 400, minimumRouteKm: 10),
        .textDoesNotFit(minimumRouteKm: 31, maximumKm: 30),
    ]

    /// Maps a text mode error to localized UI text (exhaustive for the same reason).
    public static func message(for error: TextShapeError) -> UIMessage {
        switch error {
        case .emptyText: return UIMessage("error.text.empty")
        case let .unsupportedCharacters(characters):
            return UIMessage("error.text.unsupported", arguments: [.text(characters.map(String.init).joined(separator: " "))])
        case let .tooLong(count, maximum): return UIMessage("error.text.tooLong", arguments: [.count(count), .count(maximum)])
        case .invalidOptions: return UIMessage("error.text.options")
        case let .totalOutOfRange(totalKm): return UIMessage("error.text.range", arguments: [.kilometers(totalKm)])
        case let .letterHeightTooSmall(_, minimum, minimumRouteKm):
            return UIMessage("error.text.small", arguments: [.count(Int(minimum)), .kilometers(minimumRouteKm)])
        case let .textDoesNotFit(minimumRouteKm, maximumKm):
            return UIMessage("error.text.doesNotFit", arguments: [.kilometers(minimumRouteKm), .kilometers(maximumKm)])
        }
    }

    /// Maps a matcher status to localized UI text. The switch is exhaustive on purpose: a new status
    /// case does not compile until it has a message. For a text search (`isText`) the no-route messages talk about the word
    /// and its letters and suggest a shorter word, smaller letters or another province, not "simplify the drawing".
    public static func message(for status: ShapeMatchStatus, isText: Bool = false) -> UIMessage {
        switch status {
        case let .found(count):
            return count == 1 ? UIMessage("status.found.one") : UIMessage("status.found.many", arguments: [.count(count)])
        case let .noSuitableRoute(reason):
            switch reason {
            case .noCandidatePlacements: return UIMessage(isText ? "status.noRoute.placements.text" : "status.noRoute.placements")
            case .noAlignedCandidates: return UIMessage(isText ? "status.noRoute.aligned.text" : "status.noRoute.aligned")
            case .routingFailed: return UIMessage(isText ? "status.noRoute.routing.text" : "status.noRoute.routing")
            case .belowMinimumScore: return UIMessage(isText ? "status.noRoute.score.text" : "status.noRoute.score")
            }
        case let .shapeTooLarge(requiredMeters, availableMeters):
            return UIMessage("status.tooLarge", arguments: [.kilometers(requiredMeters / 1_000), .kilometers(availableMeters / 1_000)])
        case .invalidPack:
            // The reason is a developer string; the screen shows the generic "damaged data pack" text.
            return UIMessage("error.pack.title", detail: "error.pack.body")
        }
    }

    /// Maps a normalizer error to localized UI text (exhaustive for the same reason).
    public static func message(for error: ShapeError) -> UIMessage {
        switch error {
        case .emptyDrawing: return UIMessage("error.shape.empty")
        case .invalidPoint: return UIMessage("error.shape.invalidPoint")
        case .tooFewPoints: return UIMessage("error.shape.tooFewPoints")
        case .degenerateSize: return UIMessage("error.shape.tooSmall")
        case .tooManyStrokes: return UIMessage("error.shape.tooManyStrokes")
        case .invalidOptions: return UIMessage("error.shape.options")
        case .targetOutOfRange: return UIMessage("error.shape.target")
        }
    }
}
