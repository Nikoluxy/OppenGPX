# Text mode

How a typed word becomes a route: the word is turned into one continuous stroke path in an original single-line font, and that
path goes through the same matcher as a drawing (`SHAPE-MATCHING.md`). Code: `OppenGPX/Core/TextShape/`. Tests:
`Tools/tests/swift/TextShapeTests.swift`; `Tools/tests/swift/textpreview/` draws the font and sample words as SVG.

```
text -> TextInput.normalize (Turkish uppercasing, validation)
     -> TextPathBuilder (layout, one continuous walk)   -> TextPath
     -> TextShape (samples, connectors, retraces)       -> NormalizedShape -> ShapeMatcher
```

```swift
let text = try TextShape("İstanbul")                    // path and matcher input
let size = try text.size(.routeLength(km: 15))          // or .letterHeight(meters: 500)
let outcome = try await ShapeMatcher(config: ShapeMatchConfig().forText).match(
    shape: text.shape, province: province, profile: .foot, size: size.sizing,
    rankingPenalty: TextLegibility.defaultRankingPenalty(for: text, letterHeightMeters: size.letterHeightMeters))
```

## 1. Input

- The text is composed (NFC) and uppercased with the Turkish rules (`i -> İ`, `ı -> I`). A typed capital `I` stays dotless.
- Drawable characters: `A–Z`, `Ç Ğ İ Ö Ş Ü`, digits, hyphen and space. Anything else is rejected, and the error lists each
  such character once.
- Outer spaces are removed and runs of spaces become one. At most 10 characters, spaces and hyphens included.

## 2. Font

`StrokeFont` is a single-line font defined in code, on a grid with y up, baseline 0 and cap height 6. Letters are 4 units wide
(`0` is 3; `I İ 1 -` are 2), letter spacing is 2 and word spacing 5. Strokes meet only at shared vertices.

Segments are mostly horizontal and vertical so that they can follow street grids. Diagonals appear where a letter needs them,
`C G O S` and the round parts of `B D J U` are chamfered, and `0` is a narrow rectangle where `O` is an octagon.

| Mark | Letters | How it is drawn |
|---|---|---|
| Cedilla | Ç Ş | a stroke from the bottom centre, (2,0) → (2,−1) → (1,−2) |
| Breve | Ğ | a cup (1,8) → (1.5,7) → (2.5,7) → (3,8), joined by a link from (2,6) to (2,7) |
| Dot | İ | a 1 × 1 square above the stem, joined by a link |
| Diaeresis | Ö Ü | two 1 × 1 squares, each joined by a link |

Dots are squares because the link becomes part of the route: a short vertical stroke would only look like a taller letter.

## 3. The single path

- Letters are drawn left to right, each completely before the next, and every stroke is covered.
- Walking a stroke again costs its length. A new connector costs 4 times its length, so retracing is preferred unless it is
  more than 4 times longer.
- The only connectors are the links to the marks and, between two letters, a run along the baseline, with a vertical piece
  where an end is not on the baseline (the hyphen). There is never a diagonal connector.
- The search chooses where to start in the first letter and end in the last. Costs are integers, so the result is
  deterministic.

Each letter is a small graph. For every entry point, Dijkstra over (vertex, covered strokes, used links) finds the exact
cheapest walk; a dynamic programme over the letters then chooses the entry and exit points. The result, `TextPath`, is a list
of segments marked `stroke`, `retrace` or `connector`, each with its letter.

## 4. Matcher input

`TextShape.shape` is a `NormalizedShape`: centred, y north, longest side 1.

- Stroke and retrace segments are cut into pieces of at most one grid unit, so every corner is a sample.
- Each connector piece is one `jumpSegments` entry, and walked-again strokes are listed in `retraceSegments`
  (`SHAPE-MATCHING.md` §12).
- It is closed only for a single loop (`D`, `O`, `0` alone).
- `segmentGlyphs` maps every segment to its letter, for §7.

## 5. Size

With letter height `H` and path length `P` in grid units, the total route is `H × P / 6`, connectors and retraces included.

- The route length stays within 1 to 30 km.
- The minimum letter height is **400 m**. One grid unit is then 67 m, about a street block in a dense town centre, so the
  one-unit marks can still follow streets.
- The Write mode starts at letters of 500 m, and the route length follows from the text.
- The matcher's 0.9 and 1.1 scales apply, so a minimum-size text can be placed with 360 m letters.
- **Estimated route length:** requested × 1.29 on foot, × 1.36 by bicycle (`TextRouteEstimate`), the median excess over test
  words. The real length is shown after the search.

## 6. Matching

A text search uses `ShapeMatchConfig.forText`: a waypoint every 160 m and up to 96 of them (drawings: 250 m and 48), the
connector detour cap (3 times the straight distance and 1.5 km longer, `SHAPE-MATCHING.md` §5) and the legibility-aware order
(`SHAPE-MATCHING.md` §13). The text is sized by its letter height, so the length correction and the distance-field retry of
drawings do not apply.

Routes still stray from their letters, so a matched word is often hard to read without the drawing under it. The Write mode
says so.

## 7. Per-letter legibility

`TextLegibility.letters` groups the scorer's per-stroke deviations by letter: the two-way mean deviation and the largest
Hausdorff distance, each divided by the placed letter height. A letter is **flagged** when the mean exceeds **0.09** or the
Hausdorff distance **0.40**.

The limits come from a blind reading test of 160 routed letters read by an AI model, not by people: it identified 2 of the 47
letters beyond the limits and 28 of the 113 within them. A flag therefore means "very unlikely to be read", and **no flag does
not mean readable**. The marks of `İ Ö Ü Ğ Ç Ş` are one grid unit, so a lost mark usually stays within the limits, and
connectors belong to no letter.
