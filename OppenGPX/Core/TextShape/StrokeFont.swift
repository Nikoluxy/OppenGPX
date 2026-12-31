import Foundation

/// A point of the font grid: x to the right, y **up**. The baseline is y = 0 and
/// the cap height is y = 6.
public struct FontPoint: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    @inline(__always)
    public func distance(to other: FontPoint) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}

/// A connector that may be used to reach a part of a glyph that no stroke
/// touches (a dot, the breve). Both ends are stroke vertices; links are vertical.
public struct FontLink: Equatable, Hashable, Sendable {
    public let from: FontPoint
    public let to: FontPoint
}

/// One character of the single-stroke font: centre-line polylines on the grid.
/// Strokes only meet at shared vertices.
public struct FontGlyph: Equatable, Sendable {
    public let character: Character
    /// Horizontal extent on the grid; the advance is `width` plus the spacing.
    public let width: Double
    public let strokes: [[FontPoint]]
    public let links: [FontLink]
}

/// An original single-stroke ("centre line") block font, defined in code.
///
/// Letters are mostly horizontal and vertical segments (they follow street
/// grids); diagonals appear where a letter needs them and C, G, O, S are drawn
/// as chamfered octagons. Diacritics (`docs/TEXT-MODE.md` §2):
/// - cedilla (Ç, Ş): a stroke hanging from the bottom centre of the letter;
/// - breve (Ğ): a cup above the letter, joined by a one-unit vertical link;
/// - dots (İ, Ö, Ü): one-unit squares above the letter, joined by vertical
///   links (a plain short stroke would look like a longer letter once the link
///   is part of the route).
public enum StrokeFont {
    public static let capHeight = 6.0
    /// Gap between two letters of a word.
    public static let letterSpacing = 2.0
    /// Gap between two words (replaces the letter spacing).
    public static let wordSpacing = 5.0
    /// Vertical extent every glyph stays inside (diacritics above, cedilla below).
    public static let minimumY = -2.0
    public static let maximumY = 8.0

    public static func glyph(for character: Character) -> FontGlyph? { glyphs[character] }

    /// Every character the font can draw, in table order (the space has no glyph).
    public static let supportedCharacters: [Character] = definitions.map(\.character)

    private static let glyphs: [Character: FontGlyph] =
        Dictionary(uniqueKeysWithValues: definitions.map { ($0.character, $0) })

    // MARK: - Glyph data

    private static func line(_ points: (Double, Double)...) -> [FontPoint] {
        points.map { FontPoint($0.0, $0.1) }
    }

    private static func glyph(_ character: Character, width: Double = 4, _ strokes: [[FontPoint]],
                              links: [FontLink] = []) -> FontGlyph {
        FontGlyph(character: character, width: width, strokes: strokes, links: links)
    }

    /// A one-unit square dot above cap height, centred on `x`, with the link from
    /// the letter vertex at (`x`, 6) to the middle of its lower edge.
    private static func dot(at x: Double) -> (stroke: [FontPoint], link: FontLink) {
        (line((x, 7), (x + 0.5, 7), (x + 0.5, 8), (x - 0.5, 8), (x - 0.5, 7), (x, 7)),
         FontLink(from: FontPoint(x, 6), to: FontPoint(x, 7)))
    }

    /// A one-unit square dot whose lower corner is linked to the stem below
    /// (Ü: the dots sit inside the letter's width).
    private static func cornerDot(left: Double, stemX: Double) -> (stroke: [FontPoint], link: FontLink) {
        let other = stemX == left ? left + 1 : left
        return (line((stemX, 7), (other, 7), (other, 8), (stemX, 8), (stemX, 7)),
                FontLink(from: FontPoint(stemX, 6), to: FontPoint(stemX, 7)))
    }

    /// Cedilla hanging from the bottom centre (`x` = 2).
    private static let cedilla = line((2, 0), (2, -1), (1, -2))

    // Outlines shared with the diacritic letters (vertices where diacritics attach are explicit).
    private static let cOutline = line((4, 5), (3, 6), (1, 6), (0, 5), (0, 1), (1, 0), (2, 0), (3, 0), (4, 1))
    private static let gOutline = line((4, 5), (3, 6), (2, 6), (1, 6), (0, 5), (0, 1), (1, 0), (3, 0), (4, 1), (4, 3), (2, 3))
    private static let oOutline = line((1, 0), (3, 0), (4, 1), (4, 5), (3, 6), (1, 6), (0, 5), (0, 1), (1, 0))
    private static let sOutline = line((4, 5), (3, 6), (1, 6), (0, 5), (0, 4), (1, 3), (3, 3), (4, 2), (4, 1), (3, 0),
                                       (2, 0), (1, 0), (0, 1))
    private static let uOutline = line((0, 6), (0, 1), (1, 0), (3, 0), (4, 1), (4, 6))

    private static let definitions: [FontGlyph] = {
        let iDot = dot(at: 1)
        let oDotLeft = dot(at: 1), oDotRight = dot(at: 3)
        let uDotLeft = cornerDot(left: 0, stemX: 0), uDotRight = cornerDot(left: 3, stemX: 4)
        return [
            glyph("A", [line((0, 0), (0, 3), (0, 6), (4, 6), (4, 3), (4, 0)), line((0, 3), (4, 3))]),
            glyph("B", [line((0, 3), (0, 6), (3, 6), (4, 5), (4, 4), (3, 3), (0, 3), (0, 0), (3, 0), (4, 1), (4, 2), (3, 3))]),
            glyph("C", [cOutline]),
            glyph("Ç", [cOutline, cedilla]),
            glyph("D", [line((0, 0), (0, 6), (2, 6), (4, 4), (4, 2), (2, 0), (0, 0))]),
            glyph("E", [line((4, 6), (0, 6), (0, 3), (0, 0), (4, 0)), line((0, 3), (3, 3))]),
            glyph("F", [line((4, 6), (0, 6), (0, 3), (0, 0)), line((0, 3), (3, 3))]),
            glyph("G", [gOutline]),
            glyph("Ğ", [gOutline, line((1, 8), (1.5, 7), (2, 7), (2.5, 7), (3, 8))],
                  links: [FontLink(from: FontPoint(2, 6), to: FontPoint(2, 7))]),
            glyph("H", [line((0, 0), (0, 3), (0, 6)), line((4, 0), (4, 3), (4, 6)), line((0, 3), (4, 3))]),
            glyph("I", width: 2, [line((1, 0), (1, 6))]),
            glyph("İ", width: 2, [line((1, 0), (1, 6)), iDot.stroke], links: [iDot.link]),
            glyph("J", [line((4, 6), (4, 1), (3, 0), (1, 0), (0, 1), (0, 2))]),
            glyph("K", [line((0, 0), (0, 3), (0, 6)), line((4, 6), (0, 3), (4, 0))]),
            glyph("L", [line((0, 6), (0, 0), (4, 0))]),
            glyph("M", [line((0, 0), (0, 6), (2, 3), (4, 6), (4, 0))]),
            glyph("N", [line((0, 0), (0, 6), (4, 0), (4, 6))]),
            glyph("O", [oOutline]),
            glyph("Ö", [oOutline, oDotLeft.stroke, oDotRight.stroke], links: [oDotLeft.link, oDotRight.link]),
            glyph("P", [line((0, 0), (0, 3), (0, 6), (4, 6), (4, 3), (0, 3))]),
            glyph("Q", [line((1, 0), (3, 0), (3.5, 0.5), (4, 1), (4, 5), (3, 6), (1, 6), (0, 5), (0, 1), (1, 0)),
                        line((2.5, 1.5), (3.5, 0.5), (4, 0))]),
            glyph("R", [line((0, 0), (0, 3), (0, 6), (4, 6), (4, 3), (2, 3), (0, 3)), line((2, 3), (4, 0))]),
            glyph("S", [sOutline]),
            glyph("Ş", [sOutline, cedilla]),
            glyph("T", [line((0, 6), (2, 6), (4, 6)), line((2, 6), (2, 0))]),
            glyph("U", [uOutline]),
            glyph("Ü", [uOutline, uDotLeft.stroke, uDotRight.stroke], links: [uDotLeft.link, uDotRight.link]),
            glyph("V", [line((0, 6), (2, 0), (4, 6))]),
            glyph("W", [line((0, 6), (0, 0), (2, 3), (4, 0), (4, 6))]),
            glyph("X", [line((0, 0), (2, 3), (4, 6)), line((0, 6), (2, 3), (4, 0))]),
            glyph("Y", [line((0, 6), (2, 3), (4, 6)), line((2, 3), (2, 0))]),
            glyph("Z", [line((0, 6), (4, 6), (0, 0), (4, 0))]),
            glyph("0", width: 3, [line((0, 0), (3, 0), (3, 6), (0, 6), (0, 0))]),
            glyph("1", width: 2, [line((0, 5), (1, 6), (1, 0))]),
            glyph("2", [line((0, 5), (1, 6), (3, 6), (4, 5), (4, 4), (0, 0), (4, 0))]),
            glyph("3", [line((0, 6), (4, 6), (4, 3), (4, 0), (0, 0)), line((1, 3), (4, 3))]),
            glyph("4", [line((3, 0), (3, 2), (3, 6), (0, 2), (3, 2), (4, 2))]),
            glyph("5", [line((4, 6), (0, 6), (0, 3), (3, 3), (4, 2), (4, 1), (3, 0), (0, 0))]),
            glyph("6", [line((4, 6), (0, 6), (0, 3), (0, 0), (4, 0), (4, 3), (0, 3))]),
            glyph("7", [line((0, 6), (4, 6), (1, 0))]),
            glyph("8", [line((0, 0), (4, 0), (4, 3), (4, 6), (0, 6), (0, 3), (0, 0)), line((0, 3), (4, 3))]),
            glyph("9", [line((4, 3), (0, 3), (0, 6), (4, 6), (4, 3), (4, 0), (0, 0))]),
            glyph("-", width: 2, [line((0, 3), (2, 3))]),
        ]
    }()
}
