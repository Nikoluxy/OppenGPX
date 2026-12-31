# ÖppenGPX routing engine

This document defines the cost model, the profiles, the turn penalty and the API of the local routing
engine under `OppenGPX/Core/Routing/`. The engine runs entirely on the device, on the `.ogpx` graphs in the app
bundle; it uses no network, no server and no location.

Files:

| File | Content |
|------|---------|
| `RoutingProfile.swift` | Profiles, all multipliers, access rules, turn penalty |
| `Router.swift` | Edge-based A*, workspace, binary heap, `Route` / `RoutingFailure` |
| `RoutingGraph.swift` | Memory-mapped graph reader, edge end bearings, nearest node and road |
| `ProfileComponents.swift` | Weak and strong components per profile (§9, §10) |

## 1. Search model

- **Edge-based A\*.** The search state is a directed edge:
  `state = 2 × edgeID + (forward ? 0 : 1)`; `forward` means the `nodeA → nodeB`
  direction. This way the turn penalty can be computed from the incoming and the outgoing edge.
- Initially, every edge leaving the `start` node that the profile may traverse is queued without a
  turn penalty. The first popped state whose head is the target is the best route.
- A loop edge (`nodeA == nodeB`) is tried in both directions.
- A U-turn (including turning back along the same edge) is not forbidden; it is allowed with a large
  penalty. This keeps dead ends connected.
- The heap is a binary heap with lazy deletion (no decrease-key; stale entries are skipped).
  A state for which a better cost is found can be reopened; this preserves optimality even if the
  heuristic is inconsistent at the floating-point limit.

## 2. Cost model

Metre-equivalent cost:

```
edge cost       = lengthMeters × highwayMultiplier[highwayClass] × surfaceMultiplier[surfaceClass]
transition cost = turnPenalty(turn angle)        (between two consecutive edges)
route cost      = Σ edge cost + Σ transition cost
```

- A multiplier `< 1` means preferred, `> 1` means avoided; `∞` is forbidden.
- `lengthMeters` is the haversine length of the stored (1e-6° quantised) polyline,
  rounded **up** to float32. Therefore `lengthMeters ≥ haversine(nodeA, nodeB)` is guaranteed for every
  edge (see §5).
- All constants are defined in one place, `RoutingProfile`; `Router` and the test reference use the same
  functions (`canTraverse`, `costMultiplier`, `turnPenalty`).

## 3. Profiles

`RoutingActivity.running` and `.walking` → `RoutingProfile.foot`;
`.cycling` → `RoutingProfile.bicycle`.

### 3.1 Access rules (`RoutingProfile.canTraverse`)

| Rule | Foot (`foot`) | Bicycle (`bicycle`) |
|------|---------------|---------------------|
| Access flag | `foot` required | `bicycle` required |
| `oneway` | ignored | only `nodeA → nodeB`; the reverse direction is allowed if `onewayBicycleException` is set |
| Steps (`steps` flag or class) | allowed (multiplier 1.20) | **forbidden** |

`RoutingGraph.canTraverse(edgeID:from:profile:)` delegates to this function as well.

### 3.2 Road class multipliers

| Class | Foot | Bicycle |
|-------|-----:|--------:|
| `footway`, `path`, `pedestrian` | 0.85 | 1.60 / 1.10 / 1.40 |
| `track` | 0.90 | 1.15 |
| `living_street` | 0.95 | 0.95 |
| `bridleway` | 0.95 | 1.50 |
| `cycleway` | 1.00 | **0.80** |
| `corridor` | 1.00 | 2.00 |
| `residential` | 1.00 | 1.00 |
| `service` | 1.05 | 1.10 |
| `unclassified` | 1.05 | 1.00 |
| `road` | 1.10 | 1.10 |
| `tertiary` | 1.15 | 1.05 |
| `steps` | 1.20 | ∞ |
| `secondary` | 1.30 | 1.20 |
| `primary` | 1.50 | 1.50 |
| `trunk` (and `trunk_link`) | 2.00 | 2.50 |
| `motorway` (and `motorway_link`) | 3.00 | 4.00 |
| unknown | 1.20 | 1.30 |

`*_link` roads are mapped to their main classes during production, so they get the same multiplier.

### 3.3 Surface multipliers

| Surface | Foot | Bicycle |
|---------|-----:|--------:|
| unknown | 1.00 | 1.05 |
| `asphalt`, `paved`, `concrete` | 1.00 | 1.00 |
| `chipseal`, `concrete:lanes`, `concrete:plates` | 1.00 | 1.05 |
| `paving_stones`, `compacted` | 1.00 | 1.15 |
| `fine_gravel`, `wood` | 1.00 | 1.20 |
| `metal` | 1.05 | 1.20 |
| `sett` | 1.05 | 1.30 |
| `gravel`, `unpaved`, `dirt`, `earth`, `ground`, `grass_paver` | 1.05 | 1.40 |
| `woodchips` | 1.05 | 1.80 |
| `cobblestone` | 1.10 | 1.50 |
| `clay` | 1.10 | 1.60 |
| `pebblestone` | 1.15 | 1.60 |
| `grass` | 1.15 | 1.80 |
| `unhewn_cobblestone` | 1.20 | 2.00 |
| `stepping_stones` | 1.30 | 3.00 |
| `rock` | 1.30 | 2.50 |
| `sand` | 1.40 | 2.50 |
| `mud` | 1.60 | 3.00 |

**Why these values.** They are preferences, not measurements. The ordering is: roads built for the mode (footway, path, cycleway)
come first; ordinary streets cost their length; busy roads cost more the more traffic they carry (primary 1.5, trunk 2.0 or 2.5,
motorway 3.0 or 4.0); and anything slow or uncertain for the mode costs more (steps for walkers, unpaved or rough surfaces for
bicycles, which is why the bicycle surface values run higher than the foot values). Foot values stay close to 1 because a walker
copes with almost any surface; the bicycle table is wider because surface decides whether a road is rideable. Footways are
below 1 for walkers (0.85) so that a route prefers a footway to the parallel street, and cycleways below 1 for bicycles (0.80),
which also fixes the smallest multiplier the heuristic may assume (§5). A change is made only by updating this table and
`RoutingProfile.swift` together.

## 4. Turn penalty

- **Edge end bearing:** for a flat edge (`geometryCount = 0`) it is computed from the two node
  coordinates; for an edge with geometry, the start bearing is `nodeA → first interior point` and the
  end bearing is `last interior point → nodeB`. In the local equirectangular plane it is
  `atan2(Δlon × cos φ₀, Δlat)`; `φ₀` is the latitude of the province bbox centre. For a zero-length
  segment the bearing is undefined (`nan`) and the penalty is taken as 0.
- When an edge is traversed in the reverse direction, the bearing is turned by 180°
  (`arrivalBearing`/`departureBearing`).
- **Turn angle** θ = the difference between the arrival bearing and the departure bearing, from 0°
  (straight) to 180° (turning back).
- **Penalty function** (full degree table, 181 entries):

| θ | Penalty |
|---|---------|
| θ ≤ 30° | 0 |
| 30° < θ < 165° | `maxTurnPenalty × ((θ − 30) / 135)²` |
| θ ≥ 165° (U-turn) | `uTurnPenalty` |

| Profile | `maxTurnPenalty` | `uTurnPenalty` |
|---------|-----------------:|---------------:|
| Foot | 10 m | 100 m |
| Bicycle | 25 m | 200 m |

**Why these values.** The penalties are in metre-equivalents, so a right-angle turn costs a few metres of walking or riding and a
full reversal costs much more than any normal detour. The U-turn value is deliberately large (100 m on foot, 200 m by
bicycle): it keeps a route from doubling back on itself in the open, but stays finite so that a dead-end street never makes its
far side unreachable. Bicycles pay more than walkers for the same turn because braking, turning and picking up speed again
costs more on a bicycle. The 30° dead band means ordinary road curvature never counts as a turn.

There is no transition penalty at the start node or at the intermediate points of `findRoute(through:)`.

## 5. Heuristic

```
h(v) = haversine(v, target) × profile.minimumCostMultiplier × (1 − 1e-9)
```

- `minimumCostMultiplier` = the smallest allowed road class multiplier × the smallest surface
  multiplier. Foot: 0.85 × 1.00 = **0.85**; bicycle: 0.80 × 1.00 = **0.80**.
- **Admissibility and consistency:** for every edge
  `cost ≥ lengthMeters × minimumCostMultiplier ≥ haversine(ends) × minimumCostMultiplier`
  and the turn penalty is ≥ 0. Since haversine is a metric, the triangle inequality
  `h(u) ≤ c(u,v) + h(v)` holds. The second inequality relies on the `lengthMeters ≥ chord` guarantee of
  the format (the length of an edge is computed from its quantised geometry and rounded up, so it can never be shorter than
  the chord between its ends).
- The `(1 − 1e-9)` factor absorbs last-digit differences between the production pipeline (Python) and the
  Swift haversine.
- The tests verify that the A* cost equals an independent reference Dijkstra
  (`Tools/tests/swift/RoutingTests.swift`).

## 6. Workspace and concurrency

- `RoutingWorkspace` holds, for one graph, cost (`Double`), parent (`Int32`) and generation stamp
  (`UInt32`) arrays with `2 × edgeCount` states, plus a per-node heuristic cache. Memory
  ≈ `16 B × 2E + 12 B × N` (the 16 bytes are the cost, the parent and the stamp of one state, the 12 bytes the heuristic
  cache of one node).
- The arrays are not cleared on each search; the generation counter is incremented (reset once on
  overflow). The heap capacity is kept. The only per-query allocations are the result `Route` arrays.
- `RoutingGraph` is immutable and `Sendable`; `Router` is a value type and `Sendable`.
  `RoutingWorkspace` is not shared: each task uses its own workspace (the matcher routes its finalists in parallel).

## 7. API

```swift
let router = Router(graph: graph)
let workspace = router.makeWorkspace()          // one per task

// Node to node
let route: Route? = router.route(from: a, to: b, profile: .foot, workspace: workspace)
let result: Result<Route, RoutingFailure> =
    router.findRoute(from: a, to: b, profile: .bicycle,
                     limits: RoutingLimits(maxExpandedNodes: 200_000, maxCost: 50_000),
                     workspace: workspace)

// Consecutive legs
let tour = router.findRoute(through: [a, b, c], profile: .foot, workspace: workspace)

// From map points: the start snaps to the nearest usable node, the end to the nearest
// usable node in the start node's strong component (§10).
let fromMap = router.findRoute(fromPoint: p, toPoint: q, profile: .foot,
                               maxSnapDistanceMeters: 500, workspace: workspace)
```

`Route`: `edges` (`RouteEdge(edgeID, forward)`), `nodes`, `lengthMeters`,
`cost`, `points` (direction-ordered polyline without repeated join points),
`expandedStates`.

`RoutingFailure` (the reason for `nil`):

| Case | Meaning |
|------|---------|
| `invalidNode(id)` | Node ID is outside the graph |
| `differentComponents(from:to:)` | Different connected components; no search is run |
| `unreachable` | Same component, but the profile rules (access/oneway/steps) leave no path |
| `expansionLimitReached(expanded:)` | `maxExpandedNodes` exceeded |
| `costLimitReached(maxCost:)` | All remaining candidates are above `maxCost` |
| `notEnoughWaypoints` | Fewer than 2 points for `findRoute(through:)` |
| `snapFailed(point)` | No node within `maxSnapDistanceMeters` |
| `leg(index:reason:)` | A `findRoute(through:)` leg failed |

`Router.pathCost(_:profile:)` (test support in `Tools/tests/swift/TestSupport.swift`, not part of the app) computes the cost of a
given edge sequence with the same model. `maxExpandedNodes` limits the number of expanded **states** (directed
edges).

## 8. Known limits

- The stored component IDs are computed over all edges; profile components (§9) narrow this to the profile's edges and strong
  components (§10) to the nodes that can reach each other along the allowed directions. A pair that §10 can neither prove
  reachable nor prove unreachable (two small side regions of a oneway network) is still searched, so use `RoutingLimits`.
- The turn penalty looks at the geometric angle at the node; junction type, traffic lights or turn
  restrictions (OSM `restriction`) are not modelled.
- There is no elevation (gradient) data.

## 9. Profile components

`RoutingGraph.profileComponents(for: profile) -> ProfileComponents` returns the
weakly connected components of the graph restricted to the edges the profile can
use. An edge counts if the profile may traverse it in at least one direction
(oneway is treated as undirected) and its cost multiplier is finite; steps and
non-bicycle ways therefore split the bicycle network. Rules:

- Computed lazily on first request and cached per graph for each distinct
  profile (cache key = the full `RoutingProfile` value, not just its kind).
  Thread-safe: concurrent first callers wait for one computation (lock).
- Union-find over the edge list; component IDs `0..<count` ordered by node
  count (descending, ties by lowest root node); nodes with no usable incident
  edge get `ProfileComponents.noComponent` (-1). Storage: one `Int32` per node.
- Every profile component lies inside one stored component.
- Router: `findRoute(from:to:)` returns `.unreachable` immediately when the two
  nodes are in different profile components or either has no usable edge
  (checked after the stored-component check, so `.differentComponents` is still
  reported first).
- Snapping: `RoutingGraph.nearestNode(to:profile:profileComponentID:maxDistanceMeters:)`
  and `Router.snap(_:profile:profileComponentID:maxDistanceMeters:)` only return
  nodes with at least one usable edge, optionally restricted to one profile
  component.

## 10. Strong components for directed profiles

`RoutingGraph.strongComponents(for: profile) -> StrongComponents` (lazy, cached, thread-safe
like the weak components): strongly connected components of the directed graph the profile
can traverse (oneway respected, `onewayBicycleException` honoured). Iterative Tarjan, no
recursion. For profiles that ignore oneway (foot) it is the weak partition and nothing extra
is computed. IDs `0..<count` by descending node count (ties: lowest first node), `-1` for
nodes without a usable edge.

- Same strong component => a route exists in both directions. Snapping restricted to one
  strong component (`nearestNode(to:profile:strongComponentID:)`,
  `nearestNode(to:strongComponents:componentID:)`, `Router.snap(_:profile:strongComponentID:)`)
  can never yield an unreachable pair; `Router.findRoute(fromPoint:toPoint:)` snaps the end
  into the start node's strong component.
- Different strong components do **not** mean unreachable (one can reach the other along a
  oneway). `StrongComponents.reachability(from:to:)` therefore classifies every component
  against the largest one G: does it reach G, is it reachable from G. That proves
  `.guaranteed` or `.impossible` for every pair involving G and for pairs whose reach is
  confined to G's descendants or ancestors; only pairs between two small side regions stay
  `.unknown` and are searched. The router returns `.unreachable` immediately for
  `.impossible` (after the weak-component check). `RoutingLimits` remains the safety net.
- `RoutingGraph.nearestRoad(to:strongComponents:componentID:maxDistanceMeters:...)` finds the
  nearest road segment of a component (optionally minimising distance plus an orientation
  penalty); used by the shape matcher.
