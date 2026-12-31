# OGPX binary format (version 6)

ÖppenGPX routing graphs are stored in a single `.ogpx` file. The file is
**little-endian** and suitable for direct memory mapping (`mmap`). The stored
coordinate resolution is **1e-6 degrees** (about 11 cm), and all coordinates are
kept as **uint24** offsets relative to the lower-left corner of the province bbox.

The reader accepts only `currentVersion = 6` and rejects every other version. When the layout
changes, this document and `OGPX_FORMAT_VERSION` (`Tools/build_graph.py`) and `OGPXFormat.currentVersion` change together.

What a version-6 file consists of, in file order:

- the **routing graph**: header, nodes, edges, adjacency, edge geometry and the grid index (§1 to §7). Node IDs follow the
  grid-cell order (flag `0x0010`, so the index needs no node list), the grid cell is at most 0.01°, and an edge's
  `lengthMeters` is never shorter than the chord between its ends (§3);
- the optional **boundary section** (§10): the control and display polygon of the province;
- the optional **display geometry** (§11) and **display layer** (§12): what the map and the route overlay draw. Routing
  never reads them. The header is 128 bytes; the flags `displayGeometry = 0x0040` and `displayLayer = 0x0080` announce them,
  and they follow the boundary section.

A pack is reproducible: rebuilding the same data with the same script gives the same bytes. The only byte that a rebuild for
a new data version changes is the header's data version (`uint32` `YYYYMMDD` at offset 12). `Tools/compare_packs.py` compares two
packs section by section (`--allow-data-version-change` accepts that one difference).

## 1. Header (128 bytes)

| Offset | Size | Type | Field | Description |
|------:|------:|-----|------|----------|
| 0 | 4 | `char[4]` | `magic` | `"OGPX"` |
| 4 | 2 | `uint16` | `formatVersion` | `6` for this document |
| 6 | 2 | `uint16` | `headerSize` | `128` |
| 8 | 2 | `uint16` | `provinceCode` | Plate code (1–81) |
| 10 | 2 | `uint16` | `flags` | Header flags |
| 12 | 4 | `uint32` | `dataVersion` | `YYYYMMDD` integer |
| 16 | 4 | `int32` | `minLat` | 1e-6 degrees |
| 20 | 4 | `int32` | `minLon` | 1e-6 degrees |
| 24 | 4 | `int32` | `maxLat` | 1e-6 degrees |
| 28 | 4 | `int32` | `maxLon` | 1e-6 degrees |
| 32 | 4 | `uint32` | `nodeCount` | Number of nodes |
| 36 | 4 | `uint32` | `edgeCount` | Number of edges |
| 40 | 4 | `uint32` | `adjacencyCount` | Number of adjacency records |
| 44 | 4 | `uint32` | `geometryByteCount` | Length of the geometry section in **bytes** |
| 48 | 2 | `uint16` | `gridColumns` | Number of grid columns |
| 50 | 2 | `uint16` | `gridRows` | Number of grid rows |
| 52 | 8 | `uint64` | `nodesOffset` | Offset of the node section |
| 60 | 8 | `uint64` | `edgesOffset` | Offset of the edge section |
| 68 | 8 | `uint64` | `adjacencyOffset` | Offset of the adjacency section |
| 76 | 8 | `uint64` | `geometryOffset` | Offset of the geometry section |
| 84 | 8 | `uint64` | `indexOffset` | Offset of the grid index |
| 92 | 4 | `uint32` | `boundaryByteCount` | byte length of the boundary section; `0` without the `boundary` flag |
| 96 | 8 | `uint64` | `boundaryOffset` | offset of the boundary section (= end of the grid index); `0` without the flag |
| 104 | 4 | `uint32` | `displayGeometryByteCount` | byte length of the display geometry section; `0` without the flag |
| 108 | 4 | `uint32` | `displayLayerByteCount` | byte length of the display layer section; `0` without the flag |
| 112 | 8 | `uint64` | `displayGeometryOffset` | offset of the display geometry section (= end of the boundary section); `0` without the flag |
| 120 | 8 | `uint64` | `displayLayerOffset` | offset of the display layer section (= end of the display geometry section, or of the boundary section without it); `0` without the flag |

Python pack format: `"<4sHHHHIiiiiIIIIHHQQQQQIQIIQQ"`.

`minLat/minLon/maxLat/maxLon` is the 1e-6 degree integer bbox of all stored
coordinates (nodes and interior geometry points). Node coordinates are written as
uint24 offsets relative to the lower-left corner of this bbox; therefore
`maxLat - minLat` and `maxLon - minLon` must be at most `2^24 - 1` (16.777215°).
All Turkish provinces are below this limit.

### Header flags

| Bit | Name | Meaning |
|----:|----|--------|
| `0x0001` | `extendedEdges` | Oneway/steps/surface fields on edges are valid |
| `0x0002` | `componentIDs` | The `componentId` field on nodes is valid |
| `0x0004` | `flatEdgesImplicit` | Two-point edges have no geometry; the ends come from the nodes |
| `0x0008` | `int16Geometry` | Geometry uses int16 deltas and the escape mechanism |
| `0x0010` | `cellOrderedNodes` | Node IDs are in grid-cell order; no `cellNodes` in the index |
| `0x0020` | `boundary` | **optional**: boundary section present (§10) |
| `0x0040` | `displayGeometry` | **optional**: display geometry of every edge present (§11) |
| `0x0080` | `displayLayer` | **optional**: display layer present (§12) |

The first five flags are **mandatory** (`flags & 31 == 31`); the three section flags are optional. The reader rejects a missing mandatory flag. Without the `boundary` flag,
`boundaryByteCount` and `boundaryOffset` must be `0`; with it, `boundaryOffset` must equal the offset
where the grid index ends. The sections after the grid index follow one another without gaps (boundary, display geometry, display layer,
each present exactly when its flag is set; its byte count and offset are `0` otherwise) and the file ends with the last one. The packs
of the 81 provinces carry all three. A pack without the display sections is valid (the map then draws the routing geometry);
`build_graph.py --display-meters 0` writes one.

## 2. Node record (16 bytes)

| Offset | Size | Type | Field |
|------:|------:|-----|------|
| 0 | 3 | `uint24` | `latOffset` (relative to bbox `minLat`, 1e-6 degrees) |
| 3 | 3 | `uint24` | `lonOffset` (relative to bbox `minLon`, 1e-6 degrees) |
| 6 | 4 | `uint32` | `firstAdjacency` (start in the adjacency array) |
| 10 | 4 | `uint32` | `adjacencyCount` |
| 14 | 2 | `uint16` | `componentId` |

Python encoding: two little-endian `uint24` + `"<IIH"`.

Actual coordinate: `lat = (minLat + latOffset) / 1e6`,
`lon = (minLon + lonOffset) / 1e6`.

`componentId` is assigned in order of decreasing length: `0` is the largest component.
All nodes of the same component carry the same ID. The component summary is also in
`provinces.json` as the `components` array.

## 3. Edge record (21 bytes)

| Offset | Size | Type | Field |
|------:|------:|-----|------|
| 0 | 4 | `uint32` | `nodeA` |
| 4 | 4 | `uint32` | `nodeB` |
| 8 | 4 | `float32` | `lengthMeters` |
| 12 | 4 | `uint32` | `geometryOffset` (**byte** offset in the geometry section) |
| 16 | 2 | `uint16` | `geometryCount` (number of stored **interior** vertices) |
| 18 | 1 | `uint8` | `flags` |
| 19 | 1 | `uint8` | `highwayClass` |
| 20 | 1 | `uint8` | `surfaceClass` |

Python pack format: `"<IIfIHBBB"`.

`lengthMeters`: haversine (R = 6,371,008.8 m) polyline length over the stored 1e-6°
coordinates of `[nodeA, interior points..., nodeB]`, rounded **up** to float32. As a result, for every
edge `lengthMeters ≥ haversine(nodeA, nodeB)`; the router's crow-flies A* heuristic relies on this
(`docs/ROUTING.md` §5).

The edge direction is `nodeA → nodeB`. If `geometryCount = 0`, the edge is considered flat (two
points) and its geometry consists only of the two node coordinates; `geometryOffset` is `0` in that
case. Otherwise `geometryCount` interior points are stored, and the full geometry is
rebuilt as `[nodeA, interior points..., nodeB]`.

### Edge flags

| Bit | Name | Meaning |
|----:|----|--------|
| `0x01` | `foot` | Foot access |
| `0x02` | `bicycle` | Bicycle access |
| `0x04` | `oneway` | Traversable only in the `nodeA → nodeB` direction |
| `0x08` | `steps` | `highway=steps` |
| `0x10` | `onewayBicycleException` | Bicycles may go against the oneway rule |

`oneway=-1` and `oneway=reverse` are normalised during production by reversing the
coordinate/node order, so the flag always refers to the stored direction. Roundabouts
(`junction=roundabout|circular`) count as oneway. The tags `oneway:bicycle=no` or
`cycleway:opposite*` produce the `onewayBicycleException` flag. The foot profile ignores
oneway; the bicycle profile applies `oneway` + the exception flag.

### Road class (`highwayClass`)

| Value | Class | Value | Class |
|------:|-------|------:|-------|
| 0 | unknown | 10 | `footway` |
| 1 | `motorway` | 11 | `path` |
| 2 | `trunk` | 12 | `cycleway` |
| 3 | `primary` | 13 | `track` |
| 4 | `secondary` | 14 | `steps` |
| 5 | `tertiary` | 15 | `bridleway` |
| 6 | `residential` | 16 | `unclassified` |
| 7 | `service` | 17 | `road` |
| 8 | `living_street` | 18 | `corridor` |
| 9 | `pedestrian` | | |

`*_link` roads map to their main classes (e.g. `primary_link → 3`).

### Surface class (`surfaceClass`)

`0` is unknown/unspecified. Other values:

| Value | Surface | Value | Surface |
|------:|-------|------:|-------|
| 1 | `paved` | 15 | `unpaved` |
| 2 | `asphalt` | 16 | `dirt` |
| 3 | `chipseal` | 17 | `earth` |
| 4 | `concrete` | 18 | `ground` |
| 5 | `concrete:lanes` | 19 | `grass` |
| 6 | `concrete:plates` | 20 | `grass_paver` |
| 7 | `paving_stones` | 21 | `sand` |
| 8 | `sett` | 22 | `mud` |
| 9 | `cobblestone` | 23 | `wood` |
| 10 | `unhewn_cobblestone` | 24 | `metal` |
| 11 | `compacted` | 25 | `stepping_stones` |
| 12 | `fine_gravel` | 26 | `woodchips` |
| 13 | `gravel` | 27 | `rock` |
| 14 | `pebblestone` | 28 | `clay` |

## 4. Adjacency record (8 bytes)

For each node there are `adjacencyCount` records, starting at `firstAdjacency`.

| Offset | Size | Type | Field |
|------:|------:|-----|------|
| 0 | 4 | `uint32` | `edgeId` |
| 4 | 4 | `uint32` | `otherNode` |

Python pack format: `"<II"`. Adjacency records are kept at both ends for drawing and access; a
oneway edge is also listed at both nodes. The traversal restriction is applied during routing via the
`oneway` flag (the foot profile ignores it).

## 5. Geometry section (variable length)

For each edge only the **interior** vertices are stored. `geometryOffset` is the byte offset
relative to the start of the section; `geometryCount` is the number of interior points.

The first interior point is an **absolute** uint24 pair relative to the lower-left corner of the bbox
(6 bytes):

| Offset | Size | Type | Field |
|------:|------:|-----|------|
| 0 | 3 | `uint24` | `latOffset` |
| 3 | 3 | `uint24` | `lonOffset` |

Each following interior point is an int16 delta pair relative to the previous vertex
(4 bytes). The delta is in units of 1e-6 degrees:

| Offset | Size | Type | Field |
|------:|------:|-----|------|
| 0 | 2 | `int16` | `deltaLat` |
| 2 | 2 | `int16` | `deltaLon` |

For a delta that does not fit the `int16` range, an **escape** record is used
(10 bytes):

| Offset | Size | Type | Field |
|------:|------:|-----|------|
| 0 | 2 | `int16` | `marker = -32768` |
| 2 | 4 | `int32` | `deltaLat` |
| 6 | 4 | `int32` | `deltaLon` |

When the reader sees `-32768` as the first int16 value, it reads the 10-byte escape record.
`deltaLat = -32768` is never used for normal deltas. This mechanism encodes jumps of up to
about 3.6 km losslessly while keeping the 1e-6 degree resolution.

## 6. Grid index

The section starts at `indexOffset`:

1. `gridColumns * gridRows + 1` `uint32` cell start offsets.
   The first value is `0`, the last is `nodeCount`, and the array is non-decreasing.

There is no separate node ID array: since nodes are numbered in cell order (`cellOrderedNodes`),
the nodes in cell `c` are exactly the ID range `offset[c] ..< offset[c + 1]`. Within a cell the
order is the original node order of the production pipeline (stable sort). The writer applies the
numbering to the `nodeA/nodeB` fields of the edges and to the adjacency records. On load, the reader
validates the first/last value and the non-decreasing order.

Cell order is row-major:
`row = floor((lat - minLat) / cellLat)`, `col = floor((lon - minLon) / cellLon)`.
`cellLat = (maxLat - minLat) / gridRows`, `cellLon = (maxLon - minLon) / gridColumns`.
The cell size is at most `0.01°` (about 1.1 km: a finer grid makes the nearest-node query touch fewer nodes per cell but
adds index bytes and more empty rings in sparse provinces; 0.01° was the best compromise on the large and the sparse provinces
measured); the actual size is computed as
`span / gridRows` and `span / gridColumns`. This way the writer and the reader
produce the same cell index for every node.

The nearest-node query expands ring by ring. In each ring only the perimeter of the ring is
walked (top/bottom row and left/right column; corners once). It stops when the best distance is
smaller than the lower bound of the next ring. When `maxDistanceMeters` is given, the search does
not go beyond that radius and returns `nil` if there is no node within the limit. NaN/infinite input
coordinates are rejected. The component-filtered query evaluates only nodes with the requested
`componentId` in the same walk. Candidates within a cell are ordered by a squared equirectangular
distance (scaled by `cos(query latitude)`); haversine is computed only for the winner and for close
ties that the approximation error cannot decide. The result is the same as a pure haversine ordering.

## 7. Section order and alignment

After the header the sections come in this order:

```
header     (128 B)
nodes      (16 B × nodeCount)
edges      (21 B × edgeCount)
adjacency  (8 B × adjacencyCount)
geometry   (geometryByteCount bytes)
index      (4 B × (gridColumns*gridRows + 1))
boundary   (boundaryByteCount bytes; optional, flag 0x0020)
display geometry  (displayGeometryByteCount bytes; optional, flag 0x0040)
display layer     (displayLayerByteCount bytes; optional, flag 0x0080)
```

There is no extra padding between sections; the file size is exactly the sum of the sections.
Because of the 21-byte edge records and the variable geometry, section starts may not be 4-byte
aligned. All multi-byte fields are read little-endian; the Swift reader uses `loadUnaligned` for
unaligned loads.

## 8. Versioning

- The `formatVersion` field determines the binary layout. The reader accepts only `currentVersion` (6).
- Every format change raises the version and updates this document together with `OGPX_FORMAT_VERSION` and
  `OGPXFormat.currentVersion`.

## 9. Relation to the manifest

`provinces.json` carries, for each province, the file name, byte size, SHA-256, bounding box,
node/edge counts, `componentCount`, `largestComponentId` and a per-component
`{id, nodes, edges, lengthKm}` summary. Before loading, the app verifies the size and
the SHA-256.

## 10. Boundary section

Optional (flag `0x0020`), located at `boundaryOffset` right after the grid index, length
`boundaryByteCount`. It stores the province outline twice: the **control polygon** (the
polygon the graph was clipped to and the shape matcher uses; OSM `admin_level=4` boundary
simplified to 2 m) and the **display polygon** (for the map; simplified to 30 m). Both are
multipart-aware and use the same conventions as the rest of the format: coordinates are
1e-6 degrees, delta-coded with `int16` pairs and the 10-byte escape record of §5.

```
boundary section
  uint32  controlByteCount
  uint32  displayByteCount
  control block   (controlByteCount bytes)
  display block   (displayByteCount bytes)

polygon block
  uint16  partCount
  per part:
    uint16  ringCount              ring 0 is the outer boundary, further rings are holes
    per ring:
      uint32  pointCount           closing point NOT stored (rings are implicitly closed)
      int32   latitude             first point, absolute, 1e-6 degrees
      int32   longitude
      (pointCount - 1) delta records, same as edge geometry:
        int16 deltaLat, int16 deltaLon                       (4 bytes), or
        int16 -32768, int32 deltaLat, int32 deltaLon         (10 bytes escape)
```

Unlike node and geometry coordinates the first point of a ring is absolute `int32` (the
outline may extend beyond the graph's bounding box). Ring orientation is whatever the builder
produced (shapely: exterior counter-clockwise, holes clockwise); readers must not rely on it.
Rebuilding the pack reproduces `Tools/data/work/tr-XX-control.geojson` / `-display.geojson`
exactly at 1e-6 resolution; this comparison is tested in Python (`TestBoundarySection`, exact,
skipped with a message when `Tools/data/work` is missing). The Swift tests need only the packs: they
check structure (closed-ring convention, point counts, coordinates on the 1e-6 grid, graph bounds
inside the control polygon's bounding box, sampled nodes inside the polygon) and a synthetic
multipart/hole/escape-record round trip. Readers validate every length:
`8 + controlByteCount + displayByteCount == boundaryByteCount`, ring lengths against the
remaining bytes, no trailing bytes; malformed sections throw `OGPXError.malformed`.

Swift: `RoutingGraph.hasBoundary`, `RoutingGraph.readBoundary() -> PackBoundary?`
(`control`, `display`: polygons -> rings -> `GeoPoint`); `ShapeMatchProvince(graph:)` builds the
matcher's `ProvinceBoundary` from the control polygon and records its origin in `boundarySource`
(`.pack`, `.missing` for a pack without the section, `.invalid(reason:)` for a section that cannot be
decoded; the matcher then returns `ShapeMatchStatus.invalidPack`). Python: `OGPXReader.read_boundary()`.

## 11. Display geometry section

Optional (flag `0x0040`). What the map draws for every **routing edge**: the same road as the 25 m routing geometry, simplified to **3 m**
instead (Douglas-Peucker is nested, so the display line contains every vertex of the routing line), between the same two nodes, clipped at
the same points where the province border cuts it. Routing never reads it; the route overlay, the GPX export and the displayed route
length follow it. Display vertices lie on a **4e-6 degree grid** (0.44 m north-south, 0.34 m east-west at 40 degrees; the stored position of a vertex is
at most half a step off per axis); the ends of the line are the node table's own positions, so junctions meet exactly.

```
display geometry section
  uint32 blockOffset[ceil(edgeCount / 64) + 1]     byte offset of edge 0, 64, 128 ... and of the end of the records, relative to the first record
  records, one per edge in edge order:
    uint8   vertexCount                            interior vertices; 0xFF means: a uint16 vertexCount follows
    (vertexCount) x (zigzag-varint dLat, zigzag-varint dLon)
```

A vertex is a pair of integers in grid units (`degrees x 250,000`). The first is the difference from the **grid position of node A**
(`(rawLatitude + 2) >> 2`, `(rawLongitude + 2) >> 2` of the node's 1e-6 degree integers: round half up, arithmetic shift), every later one is
the difference from the previous vertex (chained between rounded positions, so rounding never drifts). Zigzag maps a signed difference `d`
to `(d << 1) ^ (d >> 63)`; the varint is little-endian base 128 (LEB128, high bit = another byte follows). Vertices equal to the previous one
(after rounding) and a last vertex equal to node B's grid position are not stored. The line of a flat edge is `[A, B]`.

Readers validate the section by one scan (every record inside the section, the block index agreeing with the records at every 64th edge,
the last block offset equal to the length of the records) and **fall back to the routing geometry** when it fails (the graph then reports no display
geometry; nothing traps). Swift: `RoutingGraph.displayReader` (`DisplayGeometryReader`: one lock-free table of record offsets), `appendDisplayGeometry(ofEdge:forward:skipFirst:to:)`.
Python: `OGPXReader.display_geometry(edge_id)`.

The display line of an edge near the province border is made from the same pieces as the routing edge: the 3 m line of the source way segment
replaces each chord of the 25 m line, the part cut off by the border is left out, and the first and last point are the routing edge's own end points
(`display_part` in `Tools/build_graph.py`). A clip point lies on a 25 m chord, so the first display vertex after it can be up to 25 m from it: the
only place where the display line has a corner the road does not.

## 12. Display layer section

Optional (flag `0x0080`). Polylines that the map draws but routing never uses, as stand-alone vertex lists:

| group (info bits 5-6) | what |
|---|---|
| 0 `motorway` | every motorway / trunk way and their links (the routing graph holds none: foot and bicycle) |
| 1 `access` | ways of an allowed highway class that the access rules reject (`access=no/private` without a foot or bicycle exception, or neither foot nor bicycle) |
| 2 `dropped` | the edges of the connected components the pipeline drops (under 5 km or 20 edges), as their display lines |
| 3 `border` | road the simplify-then-clip step cut away at the province border: the 25 m simplification replaces a road by chords, and a chord that leaves the province polygon is cut off even when the road itself lies inside (up to 64 m of road in Istanbul); the 3 m line clipped to the polygon, minus what the edges' display lines already cover (1 m buffer), pieces of 2 m or more |

```
display layer section
  uint32 polylineCount
  int32  originLatitude, originLongitude          grid units: the minimum over all vertices
  polylines:
    uint8   info                                  bits 0-4: highway class (the same values as the edge record), bits 5-6: group
    varint  vertexCount                           at least 2 (unsigned LEB128)
    uint24  latitude offset, uint24 longitude offset   of the first vertex from the origin, grid units
    (vertexCount - 1) x (zigzag-varint dLat, zigzag-varint dLon)
```

The map's tier of a polyline follows from its highway class like an edge's (`RoadTier`: motorway, trunk, primary = major). The motorway,
access and border polylines are simplified to 3 m and clipped to the province like the routing edges; the builder's work files are
their source (`Tools/data/work/tr-NN-highways.geojson`). Validation and fallback as for the edge section (a damaged layer reads as empty).
Swift: `DisplayGeometryReader.layerCount`, `appendLayer(_:to:)`, `layerGroup(at:)`, `layerHighwayClass(at:)`. Python: `OGPXReader.read_display_layer()`.
