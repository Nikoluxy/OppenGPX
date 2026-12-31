# Shape matching

How a drawn shape, or a word (`TEXT-MODE.md`), becomes up to five routes in a province. Code:
`OppenGPX/Core/ShapeMatching/`. Tests: `ShapeMatchingTests.swift` (normalization) and `ShapeMatcherTests.swift` (matcher) in
`Tools/tests/swift/`. `Tools/tests/swift/matchbench/` runs a template search from the command line, prints the timings and
writes SVG and GPX files.

## 1. Pipeline

```
strokes -> ShapeNormalizer -> NormalizedShape (96 samples)
        -> size in metres
        -> placements on a lattice over the province                  (§4)
        -> alignment score of every placement, refinement of the best (§4)
        -> routing of 40 finalists through waypoints, spur removal    (§5)
        -> score 0-100                                                (§6)
        -> de-duplication, up to five results                         (§7)
        -> drawings: second pass at a corrected length, retries       (§11)
```

```swift
let shape = try ShapeTemplate.heart.normalizedShape()          // or ShapeNormalizer.normalize(strokes:)
let size = try ShapeSizing(mode: .routeLength, targetKm: 5)
let province = ShapeMatchProvince(graph: graph)                // build once and reuse
let outcome = try await ShapeMatcher().match(shape: shape, province: province, profile: .foot, size: size,
                                             progress: { print($0.phase, $0.percent) })
outcome.status   // .found(count:), .noSuitableRoute(reason), .shapeTooLarge(requiredMeters:availableMeters:), .invalidPack(reason:)
outcome.routes   // [ShapeMatchResult]: rank, score, components, route, placement, placedShape, ...
```

The same input gives the same output for any number of workers. Cancelling the task throws `CancellationError`.
`ShapeMatchConfig` holds every parameter below.

## 2. Components

A route can only visit roads that are connected for the profile (`ROUTING.md` §9 and §10). The matcher works in strongly
connected components: inside one, every point can reach every other, so no alignment or waypoint produces an unreachable pair.
On foot, where oneway does not apply, these are the ordinary connected components. It considers at most four components with at
least 200 nodes each (or the largest if none has that many). Istanbul's European and Asian sides are separate components, so a shape
never spans the Bosphorus.

## 3. Drawing normalization

Input is a list of strokes in canvas coordinates (x right, y down, about 0 to 1). The output is a `NormalizedShape`: 96 points
spaced along the path, centred, longest side exactly 1, aspect kept, y pointing north.

1. Reject drawings that are empty, non-finite or smaller than 0.02 of the canvas.
2. Drop near-duplicate points (0.5 % of the longest side) and single taps; merge touching strokes. Fewer than three distinct
   points is an error.
3. Simplify with Douglas-Peucker (1 % of the longest side).
4. A shape whose end is within 10 % of its start is closed onto the start.
5. Smooth lightly (two passes on a denser resampling, so corners round by about one output spacing).
6. Resample: each stroke gets samples in proportion to its length, and one connector segment (`jumpSegments`) joins
   consecutive strokes.

At most 48 strokes. The templates (heart, circle, square, triangle, star) skip simplification and smoothing.

### Size

`ShapeSizing(mode:targetKm:)`, 1 to 30 km. With `.routeLength` (what the app uses) the total path length including connectors
equals the target, because connectors are travelled too. With `.boundingBox` the longest side of the bounding box equals it.

## 4. Placement and alignment

**Lattice.** Centres lie on a lattice over the province: every 1 km where the road network is dense, every 2 km or 3 km where
it is sparse (judged by the node count of the surrounding grid cells). Each centre is tried at scales 0.9, 1.0 and 1.1; the
shape is never rotated. A placement is dropped if it does not fit the graph bounds, lies in an area with almost no nodes, or has
a sample outside the province outline or within 50 m of it (a raster mask with 50 m cells). The step grows until at most 6000 placements
remain. If the shape at the smallest scale does not fit the province bounding box, the result is `.shapeTooLarge`.

**Alignment score** (no routing). Every second sample is compared with the roads of one component:

```
cost(sample) = distance to the road segment + 0.25 × snapRadius × |sin(angle between shape and road)|
snapRadius   = clamp(0.08 × shape size, 120 m, 600 m)
```

The cheapest road within `snapRadius` counts; a miss costs the radius plus the largest angle penalty, and a placement with more
than 20 % misses is rejected. The score uses road segments and their direction, not distance to the nearest node: nodes exist
only at junctions, so node distance cannot tell a place that follows the shape from any other.

**Refinement and finalists.** The best 150 placements, at least 0.35 shape sizes apart, are moved in eight directions in steps
of 500, 250, 125, 62 and 31 m while the score improves. A shape only locks on to roads within about its snap radius, and the
lattice is 1 to 3 km coarse. The best 40, again 0.35 shape sizes apart, are routed.

## 5. Routing

- **Waypoints** are both ends of every stroke and about one sample per 250 m of path (12 to 48 of them). A waypoint takes the
  road its sample lies on, within twice the snap radius, and the end node of that road *ahead* in the drawing direction
  (*behind* for the first sample of a stroke), so the route runs along the road instead of crossing it. If that node is too far
  (more than 1.5 waypoint spacings, at least 200 m), the nearest node is used.
- **Legs** run between consecutive waypoints with a cost cap of 8 × straight distance + 800. A failing leg first tries the
  nearest node for one end, then drops an optional waypoint; a leg between two mandatory waypoints is retried without the cap.
  A candidate that needs more than 12 drops fails.
- **Spurs and U-turns.** A spur is a run out and back over the same edges. For up to four rounds, a waypoint at a spur tip is
  moved to the spur's base or skipped and the route is computed again. Remaining spurs cost score.
- **Connector detour cap** (text only). A candidate is rejected when a connector between strokes is routed more than 3 times
  its straight distance *and* more than 1.5 km longer. Both conditions are needed, so that a short connector with a high ratio
  and a long one that is slightly indirect both pass.

## 6. Scoring

All distances are in metres in a local plane around the placement. `S` is the longest side of the placed shape. Each stroke is
compared with its routed legs after resampling both to 128 points. Connector legs are excluded from the first three measures.

| Component | Measure | Sub-score (0 to 1) | Weight |
|-----------|---------|--------------------|-------:|
| Fréchet | largest discrete Fréchet distance F over the strokes | `1 - F / S / 0.25` | 0.45 |
| Hausdorff | largest symmetric Hausdorff distance H | `1 - H / S / 0.20` | 0.25 |
| Length | `r` = routed length / shape length | `1 - |ln r| / ln 1.6` | 0.10 |
| Closure (closed shapes) | gap between route start and end | `1 - gap / S / 0.05` | 0.02 |
| Spurs, U-turns | `f` = spur share of the route, `u` = U-turns | `1 - f / 0.10 - 0.10 u` | 0.10 |
| Connector (several strokes) | worst routed / straight distance | 1 up to 2, 0 at 8 | 0.03 |

`score = 100 × Σ weight × sub-score / Σ weight` over the components that apply. Fréchet and Hausdorff carry most of the
weight because length, closure and spurs are near 1 for any plausible route and would otherwise lift a poor match.

The results screen also shows two values that are not part of the score: the **mean deviation**, the average of the mean
distance from the route to the placed shape and from the shape to the route (per stroke, weighted by routed length), and the
**largest deviation**, the Hausdorff distance. The mean is two-way so that a route which skips part of the shape cannot look
close. It never exceeds the Hausdorff distance.

## 7. Selection

Candidates are ordered by score (for text, less the legibility penalty, §13; for drawings, less the length penalty, §11), so a
lower-ranked route can show a slightly higher score. Routes scoring below 35 are dropped. A route is skipped as a duplicate if
it shares at least 60 % of the shorter route's edge length with a kept one, or if its placement is within 0.12 S of one in the
same component. At most five are returned.

## 8. Concurrency

Alignment, refinement and routing run in a task group with one child per core, at most 16. Results are stored by index, so
scheduling does not change the output. Each routing worker has its own `RoutingWorkspace`. Progress phases are `preparing`,
`placing`, `aligning`, `routing`, `selecting` and, for retries, `widening`; percentages only increase within a search.

## 9. Province outline

`ShapeMatchProvince(graph:)` reads the control polygon from the pack (`OGPX-FORMAT.md` §10). A pack without one is searched
without an outline (`boundarySource == .missing`); a pack whose boundary section cannot be decoded is not searched at all
(`.invalidPack`), so that results are never silently unbounded.

## 10. Distance-field placement

A second placement method (`PlacementConfig.method == .distanceField`) scores every 50 m position instead of a lattice. Per
component it builds a raster of the distance to the nearest road and that road's direction (2 bytes per cell), evaluates the
same cost as §4 by array lookups, and passes the local minima on to the same refinement, routing and scoring. It finds the
exact place far more often than the lattice but costs much more memory and time in large provinces, so it serves only as the
retry of §11.

## 11. Route length and retries (drawings)

A route that follows a shape comes out longer than the shape. Drawings therefore correct for length
(`LengthControlConfig.drawings`); text does not, because its letter height sets the size. The target is the displayed length.

- **Pre-scale:** the shape is placed at the requested length divided by 1.30 on foot or 1.35 by bicycle, the median excess
  measured on a calibration set of 320 searches.
- **Second pass:** up to 12 of the best-shaped finalists that miss the length by more than 5 % are rescaled by requested /
  displayed length (0.5 to 1.5), refined and routed again. The first-pass route is kept, so this only adds candidates.
- **Order:** `200 × max(0, |ln(ratio)| - ln 1.07)` is subtracted from the score for ordering only. Lengths within 7 % cost
  nothing; with these settings the best route was within 10 % of the request in 85 % of the test searches that found one.
- **Retries** when nothing is found: first with the distance field (§10), then without any length correction, on the principle
  that a route of the wrong length is better than none. The bar then restarts in the `widening` phase.
- **Memory guard:** the field retry is skipped if its estimated memory exceeds 400 MB, which happens in 11 large provinces such as Ankara and Konya.
  The estimate depends only on the request and the pack, so the search stays deterministic.

## 12. Text input

Text mode builds its `NormalizedShape` itself, and uses two features that drawings do not.

- **`retraceSegments`** walk over an earlier part of the outline. Where the path turns straight back on purpose, the sample is a
  waypoint that spur removal leaves alone and the reversal is not scored as a spur. Otherwise the router would cut the stroke
  short.
- **A connector with a bend** (to a hyphen) is two consecutive jump segments, both routed as connectors.

Text searches use denser waypoints (160 m, up to 96) because a letter is small and the route follows it only as closely as the
waypoints pin it: on test words this raised the share of letters without a legibility flag from 80 % to 91 % on foot.

## 13. Legibility-aware order (text)

`match(rankingPenalty:)` receives a function whose value is subtracted from each candidate's score for the final order; the
returned score stays the plain score. Text passes `8 × min(worst letter badness, 3)`, where badness is 1 at a legibility limit
(`TEXT-MODE.md` §7). A flagged letter so costs up to 24 points in the order, enough to prefer a clearly more legible route,
and never removes one.

## 14. Limitations

- In a dense street network many places fit a shape about equally well, and the best one may not be among the 40 finalists.
- Sparse provinces have few placements and long edges, and often no route scores 35.
- Corners are rounded and routes follow blocks, so good matches typically score 65 to 80.
- Roads are found through their end nodes; an edge with both ends farther than the snap radius plus 250 m from a sample is not
  seen by the lattice method.
- No rotation. Scale varies only by 0.9 to 1.1, apart from the second pass.
- Up to 12 waypoints may be skipped, so a route can leave out part of the outline; the score reflects it.
