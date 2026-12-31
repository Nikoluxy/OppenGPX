import Foundation

/// What one segment of the text path is.
public enum TextSegmentKind: String, Equatable, Sendable {
    /// A stroke of a letter, walked for the first time.
    case stroke
    /// A stroke walked again (it adds length but nothing visible).
    case retrace
    /// A move that is not part of any letter: between letters, or to a dot or breve and back.
    case connector
}

/// One straight piece of the path, in word coordinates (grid units, y up).
public struct TextPathSegment: Equatable, Sendable {
    public let from: FontPoint
    public let to: FontPoint
    public let kind: TextSegmentKind
    /// Index into `TextPath.glyphs`; `nil` for a connector between two letters.
    public let glyphIndex: Int?
    /// This piece was walked before (a retrace, or a link walked back).
    public let isRepeat: Bool

    public var length: Double { from.distance(to: to) }
}

/// A letter of the word and its horizontal position (grid units).
public struct PlacedGlyph: Equatable, Sendable {
    public let character: Character
    public let originX: Double
    public let width: Double
}

/// One continuous walk that spells a text.
public struct TextPath: Equatable, Sendable {
    public let text: String
    public let glyphs: [PlacedGlyph]
    public let segments: [TextPathSegment]

    public var start: FontPoint { segments[0].from }
    public var end: FontPoint { segments[segments.count - 1].to }

    /// Length of the letters' strokes, each counted once.
    public var strokeLength: Double { length(of: .stroke) }
    /// Length walked again over strokes.
    public var retraceLength: Double { length(of: .retrace) }
    /// Length walked outside the letters, including links walked back.
    public var connectorLength: Double { length(of: .connector) }
    /// Connector length as it shows on a map: each connector piece once.
    public var visibleConnectorLength: Double {
        segments.reduce(0) { $0 + ($1.kind == .connector && !$1.isRepeat ? $1.length : 0) }
    }
    public var totalLength: Double { segments.reduce(0) { $0 + $1.length } }

    private func length(of kind: TextSegmentKind) -> Double {
        segments.reduce(0) { $0 + ($1.kind == kind ? $1.length : 0) }
    }
}
