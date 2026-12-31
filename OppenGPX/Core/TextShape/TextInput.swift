import Foundation

/// Why a text or a text size was rejected.
public enum TextShapeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Nothing but spaces.
    case emptyText
    /// Characters the font cannot draw, each once, in order of appearance.
    case unsupportedCharacters([Character])
    case tooLong(count: Int, maximum: Int)
    case invalidOptions(String)
    /// The requested route length or letter height gives a total outside `ShapeSizing.allowedRangeKm`.
    case totalOutOfRange(totalKm: Double)
    /// The letters would be lower than the minimum; `minimumRouteKm` is the shortest route that works.
    case letterHeightTooSmall(meters: Double, minimum: Double, minimumRouteKm: Double)
    /// Even at the minimum letter height the route is longer than the limit.
    case textDoesNotFit(minimumRouteKm: Double, maximumKm: Double)

    public var description: String {
        switch self {
        case .emptyText:
            return "The text is empty."
        case let .unsupportedCharacters(characters):
            let list = characters.map { $0.isNewline ? "line break" : "\"\($0)\"" }.joined(separator: ", ")
            return "Unsupported characters: \(list)."
        case let .tooLong(count, maximum):
            return "The text has \(count) characters; at most \(maximum) are supported."
        case let .invalidOptions(message):
            return "Invalid text options: \(message)"
        case let .totalOutOfRange(totalKm):
            return "A route of \(totalKm) km is outside \(ShapeSizing.allowedRangeKm.lowerBound)-\(ShapeSizing.allowedRangeKm.upperBound) km."
        case let .letterHeightTooSmall(meters, minimum, minimumRouteKm):
            return "Letters would be \(Int(meters)) m high (minimum \(Int(minimum)) m); use at least \(minimumRouteKm) km."
        case let .textDoesNotFit(minimumRouteKm, maximumKm):
            return "The text needs at least \(minimumRouteKm) km, more than the \(maximumKm) km limit."
        }
    }
}

/// Turkish uppercasing and validation of the typed text.
public enum TextInput {
    public static let defaultMaximumLength = 10

    /// Uppercase with the Turkish rules for the two i's (i -> İ, ı -> I).
    public static func uppercased(_ text: String) -> String {
        text.map(uppercased(character:)).joined()
    }

    private static func uppercased(character: Character) -> String {
        switch character {
        case "i": return "İ"
        case "ı": return "I"
        default: return String(character).uppercased()
        }
    }

    /// The text as it is drawn: composed, uppercased, outer spaces removed, runs
    /// of spaces collapsed to one. Throws for characters outside the font (line
    /// breaks included: single line only), empty text and more than
    /// `maximumLength` characters (spaces and hyphens count).
    public static func normalize(_ raw: String, maximumLength: Int = defaultMaximumLength) throws -> String {
        guard maximumLength >= 1 else { throw TextShapeError.invalidOptions("maximumLength must be at least 1") }
        var unsupported: [Character] = []
        var result = ""
        var pendingSpace = false
        for character in raw.precomposedStringWithCanonicalMapping {
            if character == " " {
                pendingSpace = !result.isEmpty
                continue
            }
            let upper = uppercased(character: character)
            guard upper.count == 1, let mapped = upper.first, StrokeFont.glyph(for: mapped) != nil else {
                if !unsupported.contains(character) { unsupported.append(character) }
                continue
            }
            if pendingSpace { result.append(" ") }
            pendingSpace = false
            result.append(mapped)
        }
        guard unsupported.isEmpty else { throw TextShapeError.unsupportedCharacters(unsupported) }
        guard !result.isEmpty else { throw TextShapeError.emptyText }
        guard result.count <= maximumLength else {
            throw TextShapeError.tooLong(count: result.count, maximum: maximumLength)
        }
        return result
    }
}
