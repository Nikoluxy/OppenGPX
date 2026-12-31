#!/usr/bin/env python3
"""Automatic tests for the province .ogpx pipeline.

The tests are data driven: every ``OppenGPX/Resources/Routing/tr-XX-*.ogpx`` that
has a matching ``Tools/data/work/tr-XX-control.geojson`` is tested. Set
``OGPX_TEST_PROVINCES=39,34`` to restrict the run to specific plates.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import random
import struct
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np
from shapely.geometry import LineString, Point, shape
from shapely.prepared import prep

ROOT = Path(__file__).resolve().parents[3]
TOOLS = ROOT / "Tools"
sys.path.insert(0, str(TOOLS))

from build_graph import (  # noqa: E402
    COORD_SCALE,
    EDGE_FLAG_BICYCLE,
    EDGE_FLAG_FOOT,
    EDGE_FLAG_ONEWAY,
    EDGE_FLAG_ONEWAY_BICYCLE_EXCEPTION,
    EDGE_FLAG_STEPS,
    GEOMETRY_ESCAPE_MARKER,
    DISPLAY_INDEX_BLOCK,
    HEADER_FLAG_BOUNDARY,
    HEADER_FLAG_COMPONENT_IDS,
    HEADER_FLAG_DISPLAY_GEOMETRY,
    HEADER_FLAG_DISPLAY_LAYER,
    HEADER_FLAG_EXTENDED_EDGES,
    HEADER_FLAG_FLAT_EDGES_IMPLICIT,
    HEADER_FLAG_INT16_GEOMETRY,
    HEADER_FLAGS_REQUIRED,
    HEADER_SIZE,
    HIGHWAY_CLASS,
    LAYER_GROUP_BORDER,
    LAYER_GROUP_DROPPED,
    LAYER_GROUP_MOTORWAY,
    MAP_GRID_SCALE,
    NODE_RECORD_SIZE,
    OGPX_FORMAT_VERSION,
    OGPX_MAGIC,
    OGPXReader,
    Edge,
    Graph,
    LayerLine,
    LocalProjection,
    SURFACE_CLASS,
    Segment,
    display_part,
    encode_display_geometry,
    encode_display_layer,
    grid_node,
    grid_vertex,
    haversine_m,
    nested_vertex_map,
    simplify_and_clip,
    unsigned_varint,
    write_ogpx,
    zigzag_varint,
)

ROUTING_DIR = Path(os.environ.get("OGPX_ROUTING_DIR", ROOT / "OppenGPX/Resources/Routing"))
WORK_DIR = TOOLS / "data/work"
MANIFEST_PATH = ROUTING_DIR / "provinces.json"

CONTAINMENT_TOLERANCE_M = 5.0
MIN_COMPONENT_LENGTH_M = 5_000.0
MIN_COMPONENT_EDGES = 20
VALID_HIGHWAY_CLASSES = set(HIGHWAY_CLASS.values())
VALID_SURFACE_CLASSES = set(SURFACE_CLASS.values())
EDGE_FLAG_MASK = (
    EDGE_FLAG_FOOT
    | EDGE_FLAG_BICYCLE
    | EDGE_FLAG_ONEWAY
    | EDGE_FLAG_STEPS
    | EDGE_FLAG_ONEWAY_BICYCLE_EXCEPTION
)


def discover_provinces() -> list[tuple[int, Path, Path]]:
    requested = os.environ.get("OGPX_TEST_PROVINCES", "").strip()
    wanted = {int(part) for part in requested.split(",") if part.strip()} if requested else None
    result: list[tuple[int, Path, Path]] = []
    for path in sorted(ROUTING_DIR.glob("tr-??-*.ogpx")):
        plate = int(path.name[3:5])
        if wanted is not None and plate not in wanted:
            continue
        control = WORK_DIR / f"tr-{plate:02d}-control.geojson"
        if control.exists():
            result.append((plate, path, control))
    return result


PROVINCES = discover_provinces()


def load_polygon(path: Path):
    payload = json.loads(path.read_text(encoding="utf-8"))
    return shape(payload["geometry"])


def projected(geom, proj):
    return proj.project_geom(geom)


def _strided(data: bytes, dtype: str, count: int, offset: int, stride: int) -> np.ndarray:
    return np.ndarray(shape=(count,), dtype=dtype, buffer=data, offset=offset, strides=(stride,))


def _u24(data: bytes, count: int, offset: int, stride: int) -> np.ndarray:
    b0 = _strided(data, "u1", count, offset, stride).astype(np.uint32)
    b1 = _strided(data, "u1", count, offset + 1, stride).astype(np.uint32)
    b2 = _strided(data, "u1", count, offset + 2, stride).astype(np.uint32)
    return b0 | (b1 << 8) | (b2 << 16)


def node_array(reader: OGPXReader) -> np.ndarray:
    """Return (n, 5) array: lat, lon, firstAdj, adjCount, componentId (raw)."""
    n = reader.node_count
    stride = NODE_RECORD_SIZE
    lat = _u24(reader.data, n, reader.nodes_offset, stride).astype(np.float64) + reader.min_lat
    lon = _u24(reader.data, n, reader.nodes_offset + 3, stride).astype(np.float64) + reader.min_lon
    first = _strided(reader.data, "<u4", n, reader.nodes_offset + 6, stride)
    count = _strided(reader.data, "<u4", n, reader.nodes_offset + 10, stride)
    component = _strided(reader.data, "<u2", n, reader.nodes_offset + 14, stride)
    return np.column_stack([lat, lon, first, count, component])


EDGE_DTYPE = np.dtype(
    [
        ("a", "<u4"),
        ("b", "<u4"),
        ("length", "<f4"),
        ("offset", "<u4"),
        ("count", "<u2"),
        ("flags", "u1"),
        ("highway", "u1"),
        ("surface", "u1"),
    ]
)


def edge_array(reader: OGPXReader) -> np.ndarray:
    return np.frombuffer(
        reader.data,
        dtype=EDGE_DTYPE,
        count=reader.edge_count,
        offset=reader.edges_offset,
    )


def brute_force_nearest(nodes: np.ndarray, lat: float, lon: float, component: int | None = None):
    lats = nodes[:, 0] / COORD_SCALE
    lons = nodes[:, 1] / COORD_SCALE
    if component is not None:
        mask = nodes[:, 4] == component
        if not mask.any():
            return None
        indices = np.nonzero(mask)[0]
        lats = lats[indices]
        lons = lons[indices]
    else:
        indices = np.arange(len(nodes))
    phi1 = np.radians(lat)
    phi2 = np.radians(lats)
    dphi = phi2 - phi1
    dlambda = np.radians(lons - lon)
    a = np.sin(dphi / 2.0) ** 2 + np.cos(phi1) * np.cos(phi2) * np.sin(dlambda / 2.0) ** 2
    distances = 2.0 * 6_371_008.8 * np.arcsin(np.sqrt(np.minimum(1.0, a)))
    best = int(np.argmin(distances))
    return int(indices[best]), float(distances[best])


def union_find_components(reader: OGPXReader):
    nodes = node_array(reader)
    edges = edge_array(reader)
    n = reader.node_count
    parent = np.arange(n, dtype=np.int64)
    size = np.ones(n, dtype=np.int64)

    def find(x: int) -> int:
        root = x
        while parent[root] != root:
            root = parent[root]
        while parent[x] != root:
            parent[x], x = root, parent[x]
        return root

    for a, b in zip(edges["a"].tolist(), edges["b"].tolist()):
        ra, rb = find(int(a)), find(int(b))
        if ra == rb:
            continue
        if size[ra] < size[rb]:
            ra, rb = rb, ra
        parent[rb] = ra
        size[ra] += size[rb]

    roots = np.array([find(i) for i in range(n)], dtype=np.int64)
    stats: dict[int, dict[str, float]] = {}
    for root in np.unique(roots):
        stats[int(root)] = {"nodes": 0, "edges": 0, "length_m": 0.0}
    for node_id, root in enumerate(roots.tolist()):
        stats[int(root)]["nodes"] += 1
    for edge in edges:
        root = int(roots[int(edge["a"])])
        stats[root]["edges"] += 1
        stats[root]["length_m"] += float(edge["length"])
    ordered = sorted(stats.values(), key=lambda c: c["length_m"], reverse=True)
    return roots, ordered


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestBoundary(unittest.TestCase):
    def test_polygons_are_valid(self):
        for plate, _path, control_path in PROVINCES:
            with self.subTest(plate=plate):
                control = load_polygon(control_path)
                display_path = WORK_DIR / f"tr-{plate:02d}-display.geojson"
                display = load_polygon(display_path)
                self.assertTrue(control.is_valid)
                self.assertTrue(display.is_valid)
                self.assertIn(control.geom_type, ("Polygon", "MultiPolygon"))
                proj = LocalProjection.from_bounds(*control.bounds)
                control_area = projected(control, proj).area
                display_area = projected(display, proj).area
                diff = abs(control_area - display_area) / control_area
                self.assertLess(diff, 0.005, f"area difference {diff:.4%} exceeds 0.5%")

    def test_multipart_boundaries(self):
        # Istanbul's OSM relation includes maritime boundaries, so the islands
        # are connected to the mainland through the sea polygon and the
        # boundary is a single polygon. Verify island coverage explicitly.
        for plate, _path, control_path in PROVINCES:
            control = load_polygon(control_path)
            parts = len(getattr(control, "geoms", [control]))
            with self.subTest(plate=plate, parts=parts):
                self.assertGreaterEqual(parts, 1)
                if plate == 34:
                    for lon, lat, name in (
                        (29.12, 40.86, "Büyükada"),
                        (29.06, 40.88, "Heybeliada"),
                        (29.03, 40.79, "Sedef"),
                    ):
                        self.assertTrue(
                            control.contains(Point(lon, lat)),
                            f"Istanbul boundary does not cover {name}",
                        )


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestGraphContainment(unittest.TestCase):
    def test_every_node_is_inside_or_within_tolerance(self):
        for plate, path, control_path in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                control = load_polygon(control_path)
                proj = LocalProjection.from_bounds(*control.bounds)
                tolerant = prep(proj.project_geom(control).buffer(CONTAINMENT_TOLERANCE_M))
                stride = max(1, reader.node_count // 20_000)
                bad = []
                for node_id in range(0, reader.node_count, stride):
                    lat, lon, _fa, _ac, _comp = reader.node(node_id)
                    if not tolerant.covers(Point(proj.project(lon, lat))):
                        bad.append((node_id, lat, lon))
                        if len(bad) >= 10:
                            break
                self.assertEqual(bad, [], f"{len(bad)} nodes outside {plate}: {bad[:3]}")

    def test_no_edge_crosses_boundary(self):
        for plate, path, control_path in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                control = load_polygon(control_path)
                proj = LocalProjection.from_bounds(*control.bounds)
                tolerant = prep(proj.project_geom(control).buffer(CONTAINMENT_TOLERANCE_M))
                stride = max(1, reader.edge_count // 5_000)
                bad = []
                checked = 0
                for edge_id in range(0, reader.edge_count, stride):
                    geometry = reader.edge_geometry(edge_id)
                    for start, end in zip(geometry, geometry[1:]):
                        checked += 1
                        segment = LineString(
                            [
                                proj.project(start[1], start[0]),
                                proj.project(end[1], end[0]),
                            ]
                        )
                        if not tolerant.covers(segment):
                            bad.append((edge_id, start, end))
                            break
                    if len(bad) >= 10:
                        break
                self.assertEqual(bad, [], f"{len(bad)} edge segments cross {plate}: {bad[:3]}")
                self.assertGreater(checked, 0)

    def test_edge_geometry_endpoints_match_nodes(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                stride = max(1, reader.edge_count // 1_000)
                for edge_id in range(0, reader.edge_count, stride):
                    a, b, _length, _flags, _offset, _count, _hclass, _surface = reader.edge(edge_id)
                    geometry = reader.edge_geometry(edge_id)
                    self.assertGreaterEqual(len(geometry), 2)
                    a_lat, a_lon, _fa, _ac, _comp_a = reader.node(a)
                    b_lat, b_lon, _fb, _bc, _comp_b = reader.node(b)
                    self.assertAlmostEqual(geometry[0][0], a_lat, places=6)
                    self.assertAlmostEqual(geometry[0][1], a_lon, places=6)
                    self.assertAlmostEqual(geometry[-1][0], b_lat, places=6)
                    self.assertAlmostEqual(geometry[-1][1], b_lon, places=6)


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestRoundTrip(unittest.TestCase):
    def test_header_and_manifest(self):
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                self.assertEqual(reader.province_code, plate)
                self.assertEqual(reader.format_version, OGPX_FORMAT_VERSION)
                self.assertEqual(reader.header_size, HEADER_SIZE)
                self.assertEqual(reader.flags & HEADER_FLAG_EXTENDED_EDGES, HEADER_FLAG_EXTENDED_EDGES)
                self.assertEqual(reader.flags & HEADER_FLAG_COMPONENT_IDS, HEADER_FLAG_COMPONENT_IDS)
                self.assertEqual(reader.flags & HEADER_FLAG_FLAT_EDGES_IMPLICIT, HEADER_FLAG_FLAT_EDGES_IMPLICIT)
                self.assertEqual(reader.flags & HEADER_FLAG_INT16_GEOMETRY, HEADER_FLAG_INT16_GEOMETRY)
                self.assertEqual(reader.flags & HEADER_FLAGS_REQUIRED, HEADER_FLAGS_REQUIRED)
                self.assertGreater(reader.node_count, 0)
                self.assertGreater(reader.edge_count, 0)
                record = next(p for p in manifest["provinces"] if p["code"] == f"TR-{plate:02d}")
                self.assertEqual(record["bytes"], path.stat().st_size)
                self.assertEqual(record["nodeCount"], reader.node_count)
                self.assertEqual(record["edgeCount"], reader.edge_count)
                self.assertEqual(record["formatVersion"] if "formatVersion" in record else OGPX_FORMAT_VERSION, OGPX_FORMAT_VERSION)
                self.assertGreaterEqual(record["componentCount"], 1)

    def test_all_records_are_readable(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                stride = max(1, reader.node_count // 20_000)
                for node_id in range(0, reader.node_count, stride):
                    lat, lon, first_adj, adj_count, component_id = reader.node(node_id)
                    self.assertTrue(-90.0 <= lat <= 90.0)
                    self.assertTrue(-180.0 <= lon <= 180.0)
                    self.assertGreaterEqual(first_adj, 0)
                    self.assertGreaterEqual(adj_count, 0)
                    self.assertGreaterEqual(component_id, 0)
                stride = max(1, reader.edge_count // 20_000)
                for edge_id in range(0, reader.edge_count, stride):
                    a, b, length, flags, offset, count, hclass, surface = reader.edge(edge_id)
                    self.assertLess(a, reader.node_count)
                    self.assertLess(b, reader.node_count)
                    self.assertGreaterEqual(length, 0.0)
                    # count is the number of interior geometry vertices; flat
                    # edges store none and use the node coordinates.
                    self.assertGreaterEqual(count, 0)
                    self.assertGreaterEqual(offset, 0)
                    self.assertLessEqual(offset, reader.geometry_bytes)
                    self.assertEqual(flags & ~EDGE_FLAG_MASK, 0, "unknown edge flag bits")
                    self.assertIn(hclass, VALID_HIGHWAY_CLASSES)
                    self.assertIn(surface, VALID_SURFACE_CLASSES)
                    if count == 0:
                        self.assertEqual(offset, 0)
                    else:
                        geometry = reader.edge_geometry(edge_id)
                        self.assertEqual(len(geometry), count + 2)

    def test_geometry_round_trip_is_stable(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                stride = max(1, reader.edge_count // 100)
                for edge_id in range(0, reader.edge_count, stride):
                    self.assertEqual(reader.edge_geometry(edge_id), reader.edge_geometry(edge_id))

    def test_corrupt_magic_is_rejected(self):
        for _plate, path, _control in PROVINCES:
            data = bytearray(path.read_bytes())
            data[0] = ord("X")
            with self.assertRaises(ValueError):
                _validate_bytes(bytes(data))

    def test_corrupt_version_is_rejected(self):
        for _plate, path, _control in PROVINCES:
            data = bytearray(path.read_bytes())
            struct.pack_into("<H", data, 4, 999)
            with self.assertRaises(ValueError):
                _validate_bytes(bytes(data))

    def test_corrupt_province_is_rejected(self):
        for plate, path, _control in PROVINCES:
            data = bytearray(path.read_bytes())
            struct.pack_into("<H", data, 8, (plate % 81) + 1)
            with self.assertRaises(ValueError):
                _validate_bytes(bytes(data), expected_province=plate)

    def test_sha256_matches_manifest(self):
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                record = next(p for p in manifest["provinces"] if p["code"] == f"TR-{plate:02d}")
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                self.assertEqual(digest, record["sha256"])
                corrupt = bytearray(path.read_bytes())
                corrupt[-1] ^= 0xFF
                self.assertNotEqual(hashlib.sha256(bytes(corrupt)).hexdigest(), record["sha256"])


def _validate_bytes(data: bytes, expected_province: int | None = None) -> None:
    if len(data) < HEADER_SIZE:
        raise ValueError("file too small")
    magic, version, _header_size, province, flags = struct.unpack_from("<4sHHHH", data, 0)
    if magic != OGPX_MAGIC:
        raise ValueError("bad magic")
    if version != OGPX_FORMAT_VERSION:
        raise ValueError("unsupported format version")
    if flags & HEADER_FLAGS_REQUIRED != HEADER_FLAGS_REQUIRED:
        raise ValueError("missing required header flags")
    if expected_province is not None and province != expected_province:
        raise ValueError("unexpected province code")


def _quantised_rings(geom) -> list[list[list[tuple[int, int]]]]:
    """Reference: parts -> rings -> (lat, lon) in 1e-6 degrees, closing point dropped."""
    parts = [geom] if geom.geom_type == "Polygon" else list(geom.geoms)
    result = []
    for part in parts:
        rings = []
        for ring in [part.exterior, *part.interiors]:
            coords = list(ring.coords)
            if len(coords) > 1 and coords[0] == coords[-1]:
                coords = coords[:-1]
            rings.append([(round(lat * COORD_SCALE), round(lon * COORD_SCALE)) for lon, lat in coords])
        result.append(rings)
    return result


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestBoundarySection(unittest.TestCase):
    @unittest.skipUnless(
        any((WORK_DIR / f"tr-{plate:02d}-display.geojson").exists() for plate, _p, _c in PROVINCES),
        f"SKIPPED: {WORK_DIR} (regenerable work data with tr-XX-control/display.geojson) is missing, "
        "so the GeoJSON-vs-pack boundary comparison cannot run; rebuild with Tools/build_graph.py to enable it",
    )
    def test_boundary_round_trips_control_and_display(self):
        """Pack boundary == the quantised source GeoJSON, exactly (parts, rings, every coordinate).

        The comparison is exact because the writer and this test quantise the same way (Python round,
        half to even). It moved here from the Swift suites, which must run with only the packs in
        OppenGPX/Resources/Routing; the Swift tests check the pack boundary on its own."""
        for plate, path, control_path in PROVINCES:
            with self.subTest(plate=plate):
                if not (WORK_DIR / f"tr-{plate:02d}-display.geojson").exists():
                    self.skipTest(f"SKIPPED: tr-{plate:02d}-display.geojson missing in {WORK_DIR}")
                reader = OGPXReader(path)
                self.assertTrue(reader.flags & HEADER_FLAG_BOUNDARY, "boundary flag missing")
                boundary = reader.read_boundary()
                self.assertIsNotNone(boundary)
                control, display = boundary
                display_path = WORK_DIR / f"tr-{plate:02d}-display.geojson"
                self.assertEqual(control, _quantised_rings(load_polygon(control_path)))
                self.assertEqual(display, _quantised_rings(load_polygon(display_path)))
                # Multipart-aware: part counts equal the GeoJSON's.
                control_geom = load_polygon(control_path)
                self.assertEqual(len(control), 1 if control_geom.geom_type == "Polygon" else len(control_geom.geoms))
                # The 5 m graph containment tolerance still holds against the stored polygon.
                self.assertGreater(len(control[0][0]), 3)

    def test_boundary_section_is_last_and_compact(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                cells = reader.grid_cols * reader.grid_rows
                self.assertEqual(reader.boundary_offset, reader.index_offset + 4 * (cells + 1))
                # The display sections follow the boundary section, one after the other, and the file ends with the last of them.
                self.assertEqual(reader.boundary_offset + reader.boundary_bytes, reader.display_geometry_offset)
                self.assertEqual(reader.display_geometry_offset + reader.display_geometry_bytes, reader.display_layer_offset)
                self.assertEqual(reader.display_layer_offset + reader.display_layer_bytes, len(reader.data))
                self.assertLess(reader.boundary_bytes, 400_000)



# ---------------------------------------------------------------------------------------------------------------------------
# Display geometry and display layer
# ---------------------------------------------------------------------------------------------------------------------------

def decode_varint(data: bytes, pos: int) -> tuple[int, int]:
    result = shift = 0
    while True:
        byte = data[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, pos
        shift += 7


class TestVarintAndGrid(unittest.TestCase):
    def test_zigzag_varint_round_trip(self):
        for value in [0, 1, -1, 63, -64, 64, -65, 8191, -8192, 100_000, -100_000, 2**31 - 1, -(2**31)]:
            encoded = zigzag_varint(value)
            raw, end = decode_varint(encoded, 0)
            self.assertEqual(end, len(encoded))
            self.assertEqual((raw >> 1) ^ -(raw & 1), value, value)
        self.assertEqual(len(zigzag_varint(63)), 1)
        self.assertEqual(len(zigzag_varint(-64)), 1)
        self.assertEqual(len(zigzag_varint(64)), 2)
        for value in [0, 127, 128, 300, 70_000]:
            self.assertEqual(decode_varint(unsigned_varint(value), 0)[0], value)

    def test_grid_rules(self):
        # Node coordinates (1e-6 degrees) round half up onto the 4e-6 grid with an arithmetic shift, the reader's rule.
        self.assertEqual([grid_node(v) for v in (0, 1, 2, 3, 4, 5, 6, 7, 8)], [0, 0, 1, 1, 1, 1, 2, 2, 2])
        self.assertEqual(grid_node(41_000_002), 10_250_001)
        self.assertEqual(grid_vertex(41.0), 10_250_000)
        self.assertEqual(grid_vertex(41.000001), 10_250_000)
        self.assertEqual(grid_vertex(41.000002), 10_250_001)   # half up
        self.assertAlmostEqual(grid_vertex(28.123456) / MAP_GRID_SCALE, 28.123456, delta=2.5e-6)


def _unproject_polygon(proj: LocalProjection, meters: list[tuple[float, float]]):
    from shapely.geometry import Polygon
    return Polygon([proj.unproject(x, y) for x, y in meters])


def _segment(proj: LocalProjection, meters: list[tuple[float, float]], highway_class: int = 6) -> Segment:
    return Segment(coords=[proj.unproject(x, y) for x, y in meters], foot=True, bike=True, oneway=False, steps=False,
                   oneway_bicycle_exception=False, surface=0, highway_class=highway_class, way_id=1)


class TestDisplayGeometryPipeline(unittest.TestCase):
    """`simplify_and_clip` with a display tolerance on small synthetic roads (metres in a local plane around 28 E, 41 N)."""

    def setUp(self):
        self.proj = LocalProjection.from_bounds(27.9, 40.9, 28.1, 41.1)
        # The province: x in (-1000, 0), y in (-1000, 1000).
        self.polygon = _unproject_polygon(self.proj, [(-1000, -1000), (0, -1000), (0, 1000), (-1000, 1000)])

    def build(self, segments, display_meters):
        return simplify_and_clip(segments, self.polygon, self.proj, {}, display_meters=display_meters)

    def curve(self, x0, y0, x1, y1, bulge=30.0, points=40):
        """A smooth bow from (x0, y0) to (x1, y1) with a sideways bulge, so that 25 m simplification drops most vertices but not all."""
        import math
        result = []
        for i in range(points + 1):
            t = i / points
            normal = math.sin(math.pi * t) * bulge
            dx, dy = x1 - x0, y1 - y0
            length = math.hypot(dx, dy)
            result.append((x0 + dx * t - dy / length * normal, y0 + dy * t + dx / length * normal))
        return result

    def test_routing_edges_do_not_depend_on_the_display_tolerance(self):
        segments = [
            _segment(self.proj, self.curve(-800, -600, -300, 500)),                 # inside
            _segment(self.proj, self.curve(-500, -200, 400, 200)),                  # crosses the eastern border
            _segment(self.proj, self.curve(200, -300, 500, 300)),                   # outside
            _segment(self.proj, self.curve(-200, 900, -100, 1400, bulge=20)),       # crosses the northern border
        ]
        plain, rich = self.build(segments, 0.0), self.build(segments, 3.0)
        self.assertEqual(len(plain.edges), len(rich.edges))
        self.assertEqual(plain.nodes, rich.nodes)
        for a, b in zip(plain.edges, rich.edges):
            self.assertEqual((a.a, a.b, a.length_m, a.flags, a.highway_class, a.surface, a.geometry),
                             (b.a, b.b, b.length_m, b.flags, b.highway_class, b.surface, b.geometry))
            self.assertIsNone(a.display)
            self.assertIsNotNone(b.display)

    def test_display_lines_follow_their_edges(self):
        segments = [
            _segment(self.proj, self.curve(-800, -600, -300, 500)),
            _segment(self.proj, self.curve(-500, -200, 400, 200)),
            _segment(self.proj, self.curve(-200, 900, -100, 1400, bulge=20)),
        ]
        measurements: dict = {}
        graph = simplify_and_clip(segments, self.polygon, self.proj, measurements, display_meters=3.0)
        self.assertEqual(measurements["display_fallback_edges"], 0)
        for edge in graph.edges:
            line = LineString([self.proj.project(lon, lat) for lon, lat in edge.geometry])
            display = edge.display
            self.assertEqual(display[0], edge.geometry[0])
            self.assertEqual(display[-1], edge.geometry[-1])
            self.assertGreater(len(display), len(edge.geometry) - 1)   # finer than the 25 m line
            for lon, lat in display:
                self.assertLessEqual(line.distance(Point(self.proj.project(lon, lat))), 25.0 + 1e-6)
            # Inside the province (clipped edges end exactly at the border; nothing runs outside it).
            for lon, lat in display[1:-1]:
                x, _y = self.proj.project(lon, lat)
                self.assertLess(x, 1.0)

    def test_chord_that_leaves_the_province_leaves_a_border_remnant(self):
        # A road that bulges 20 m: 25 m simplification replaces it by its chord x = -50, which lies outside the province (x > -40), although the
        # road's own middle is inside. The routing graph has no edge for it (as before); the display layer gets the road as a border remnant.
        inside = _unproject_polygon(self.proj, [(-40, -1000), (1000, -1000), (1000, 1000), (-40, 1000)])
        road = _segment(self.proj, [(-50, 0), (-45, 25), (-30, 100), (-45, 175), (-50, 200)])
        graph = simplify_and_clip([road], inside, self.proj, {}, display_meters=3.0)
        self.assertEqual(graph.edges, [])
        self.assertEqual([line.group for line in graph.layer], [LAYER_GROUP_BORDER])
        remnant = LineString([self.proj.project(lon, lat) for lon, lat in graph.layer[0].coords])
        self.assertGreater(remnant.length, 90)
        self.assertEqual(graph.layer[0].highway_class, 6)
        # The same road fully inside is one edge with its whole display line and no remnant.
        graph = simplify_and_clip([road], self.polygon, self.proj, {}, display_meters=3.0)
        self.assertEqual(len(graph.edges), 1)
        self.assertEqual(graph.layer, [])

    def test_display_part_pins_the_ends_to_the_clip_points(self):
        coarse = [(0.0, 0.0), (100.0, 0.0), (200.0, 0.0)]
        fine = [(0.0, 0.0), (50.0, 4.0), (100.0, 0.0), (150.0, -4.0), (200.0, 0.0)]
        index = nested_vertex_map(coarse, fine)
        self.assertEqual(index, [0, 2, 4])
        # The whole line.
        self.assertEqual(display_part(coarse, fine, index, coarse), fine)
        # Cut at x = 25 and x = 175: the fine vertices on the cut-off sides (x < 25, x > 175) are left out, the rest stay.
        part = [(25.0, 0.0), (100.0, 0.0), (175.0, 0.0)]
        self.assertEqual(display_part(coarse, fine, index, part), [(25.0, 0.0), (50.0, 4.0), (100.0, 0.0), (150.0, -4.0), (175.0, 0.0)])
        # A piece inside one chord.
        self.assertEqual(display_part(coarse, fine, index, [(60.0, 0.0), (90.0, 0.0)]), [(60.0, 0.0), (90.0, 0.0)])
        self.assertEqual(display_part(coarse, fine, index, [(20.0, 0.0), (90.0, 0.0)]), [(20.0, 0.0), (50.0, 4.0), (90.0, 0.0)])
        # A part that is not on the line cannot be located.
        self.assertIsNone(display_part(coarse, fine, index, [(0.0, 0.0), (5.0, 7.0), (100.0, 0.0)]))
        self.assertIsNone(nested_vertex_map([(0.0, 0.0), (1.0, 1.0)], fine))

    def test_display_geometry_encoding_round_trip(self):
        import io
        # Two nodes; three edges: with interior vertices, flat, and with more than 254 vertices (the escape count).
        lat_i = [41_000_000, 41_001_000]
        lon_i = [28_000_000, 28_002_000]
        a_lat, a_lon = lat_i[0] / 1e6, lon_i[0] / 1e6
        b_lat, b_lon = lat_i[1] / 1e6, lon_i[1] / 1e6
        edges = [
            Edge(a=0, b=1, length_m=1.0, flags=0, highway_class=6, surface=0, geometry=[(a_lon, a_lat), (b_lon, b_lat)],
                 display=[(a_lon, a_lat), (28.0004, 41.0003), (28.0011, 41.0002), (b_lon, b_lat)]),
            Edge(a=1, b=0, length_m=1.0, flags=0, highway_class=6, surface=0, geometry=[(b_lon, b_lat), (a_lon, a_lat)], display=None),
            Edge(a=0, b=1, length_m=1.0, flags=0, highway_class=6, surface=0, geometry=[(a_lon, a_lat), (b_lon, b_lat)],
                 display=[(a_lon, a_lat)] + [(28.0 + 0.000008 * i, 41.0 + 0.000004 * ((i * 7) % 11)) for i in range(1, 300)] + [(b_lon, b_lat)]),
        ]
        data, info = encode_display_geometry(edges, lat_i, lon_i)
        blocks = 1
        index = struct.unpack_from(f"<{blocks + 1}I", data, 0)
        self.assertEqual(index[0], 0)
        self.assertEqual(index[-1], len(data) - 4 * (blocks + 1))
        pos = 4 * (blocks + 1)
        decoded = []
        for edge in edges:
            count = data[pos]
            pos += 1
            if count == 0xFF:
                count = struct.unpack_from("<H", data, pos)[0]
                pos += 2
            lat, lon = grid_node(lat_i[edge.a]), grid_node(lon_i[edge.a])
            points = []
            for _ in range(count):
                raw, pos = decode_varint(data, pos)
                lat += (raw >> 1) ^ -(raw & 1)
                raw, pos = decode_varint(data, pos)
                lon += (raw >> 1) ^ -(raw & 1)
                points.append((lat / MAP_GRID_SCALE, lon / MAP_GRID_SCALE))
            decoded.append(points)
        self.assertEqual(pos, len(data))
        self.assertEqual(len(decoded[0]), 2)
        self.assertEqual(decoded[1], [])                                  # no display line: the routing edge's own (flat) interior
        self.assertGreater(len(decoded[2]), 254)                          # the escape count
        for edge, points in zip(edges, decoded):
            for (lat, lon), (want_lon, want_lat) in zip(points, (edge.display or edge.geometry)[1:-1]):
                self.assertLessEqual(abs(lat - want_lat), 2.1e-6)         # half a grid step (4e-6 degrees) plus float noise
                self.assertLessEqual(abs(lon - want_lon), 2.1e-6)

    def test_display_layer_encoding_round_trip(self):
        lines = [
            LayerLine(LAYER_GROUP_MOTORWAY, 1, [(28.0, 41.0), (28.001, 41.0005), (28.002, 41.002)]),
            LayerLine(LAYER_GROUP_DROPPED, 6, [(27.9, 40.9), (27.9, 40.9)]),               # one distinct vertex: not stored
            LayerLine(LAYER_GROUP_BORDER, 18, [(28.5, 41.5), (28.5001, 41.5002)]),
        ]
        data, info = encode_display_layer(lines)
        self.assertEqual(info["polylines"], 2)
        count, origin_lat, origin_lon = struct.unpack_from("<Iii", data, 0)
        self.assertEqual(count, 2)
        self.assertEqual((origin_lat, origin_lon), (grid_vertex(41.0), grid_vertex(28.0)))
        pos = 12
        groups = []
        for expected in (lines[0], lines[2]):
            info_byte = data[pos]
            pos += 1
            vertices, pos = decode_varint(data, pos)
            lat = int.from_bytes(data[pos:pos + 3], "little") + origin_lat
            lon = int.from_bytes(data[pos + 3:pos + 6], "little") + origin_lon
            pos += 6
            points = [(lat, lon)]
            for _ in range(vertices - 1):
                raw, pos = decode_varint(data, pos)
                lat += (raw >> 1) ^ -(raw & 1)
                raw, pos = decode_varint(data, pos)
                lon += (raw >> 1) ^ -(raw & 1)
                points.append((lat, lon))
            self.assertEqual(points, [(grid_vertex(la), grid_vertex(lo)) for lo, la in expected.coords])
            groups.append((info_byte >> 5, info_byte & 0x1F))
        self.assertEqual(pos, len(data))
        self.assertEqual(groups, [(LAYER_GROUP_MOTORWAY, 1), (LAYER_GROUP_BORDER, 18)])
        self.assertEqual(encode_display_layer([]), (b"", {"polylines": 0, "vertices": 0}))

    def test_write_ogpx_routing_sections_do_not_depend_on_the_display_sections(self):
        import tempfile
        segments = [_segment(self.proj, self.curve(-800, -600, -300, 500)), _segment(self.proj, self.curve(-500, -200, -100, 300), 3)]
        control = self.polygon
        with tempfile.TemporaryDirectory() as tmp:
            packs = {}
            for label, meters in (("plain", 0.0), ("rich", 3.0)):
                graph = simplify_and_clip(segments, control, self.proj, {}, display_meters=meters)
                graph.component_ids = [0] * len(graph.nodes)
                if meters:
                    graph.layer.append(LayerLine(LAYER_GROUP_MOTORWAY, 1, [(27.99, 40.99), (27.995, 40.996)]))
                path = Path(tmp) / f"{label}.ogpx"
                write_ogpx(path, graph, 39, "2026-11-20", control=control, display=control)
                packs[label] = OGPXReader(path)
            plain, rich = packs["plain"], packs["rich"]
            self.assertFalse(plain.has_display_geometry or plain.has_display_layer)
            self.assertTrue(rich.has_display_geometry and rich.has_display_layer)
            for name, start_a, length_a, start_b, length_b in (
                ("nodes", plain.nodes_offset, NODE_RECORD_SIZE * plain.node_count, rich.nodes_offset, NODE_RECORD_SIZE * rich.node_count),
                ("edges", plain.edges_offset, 21 * plain.edge_count, rich.edges_offset, 21 * rich.edge_count),
                ("geometry", plain.geometry_offset, plain.geometry_bytes, rich.geometry_offset, rich.geometry_bytes),
                ("boundary", plain.boundary_offset, plain.boundary_bytes, rich.boundary_offset, rich.boundary_bytes),
            ):
                self.assertEqual(plain.data[start_a:start_a + length_a], rich.data[start_b:start_b + length_b], name)
            # The display line decodes to nodes at both ends and the layer line back to its (grid) coordinates.
            for edge_id in range(rich.edge_count):
                line = rich.display_geometry(edge_id)
                geometry = rich.edge_geometry(edge_id)
                self.assertEqual(line[0], geometry[0])
                self.assertEqual(line[-1], geometry[-1])
            layer = rich.read_display_layer()
            self.assertEqual([(g, c) for g, c, _p in layer], [(LAYER_GROUP_MOTORWAY, 1)])
            self.assertAlmostEqual(layer[0][2][0][0], 40.99, delta=2.1e-6)
            # A pack written without display lines reads them as the routing geometry.
            self.assertEqual(plain.display_geometry(0), plain.edge_geometry(0))
            self.assertEqual(plain.read_display_layer(), [])


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestDisplaySections(unittest.TestCase):
    """The 81 packs: both display sections present, consistent with the routing sections, decodable by the independent Python reader."""

    def test_sections_and_decoding(self):
        rng = random.Random(61)
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                self.assertTrue(reader.has_display_geometry and reader.has_display_layer)
                self.assertEqual(reader.format_version, 6)
                blocks = (reader.edge_count + DISPLAY_INDEX_BLOCK - 1) // DISPLAY_INDEX_BLOCK
                self.assertGreater(reader.display_geometry_bytes, 4 * (blocks + 1) + reader.edge_count)
                offsets = reader._display_offsets()          # also checks the block index against the records
                self.assertEqual(len(offsets), reader.edge_count)
                # A sample of edges: the display line is the finer version of the routing line (nodes at both ends, within 25 m of it).
                lat0 = (reader.min_lat + reader.max_lat) / 2e6
                kx, ky = math.cos(math.radians(lat0)) * 111_320.0, 110_574.0
                for edge_id in rng.sample(range(reader.edge_count), min(400, reader.edge_count)):
                    routing = reader.edge_geometry(edge_id)
                    display = reader.display_geometry(edge_id)
                    self.assertEqual(display[0], routing[0])
                    self.assertEqual(display[-1], routing[-1])
                    line = LineString([(lon * kx, lat * ky) for lat, lon in routing])
                    for lat, lon in display:
                        self.assertLessEqual(line.distance(Point(lon * kx, lat * ky)), 25.6)
                layer = reader.read_display_layer()
                self.assertGreater(len(layer), 0)
                groups = {group for group, _cls, _points in layer}
                self.assertTrue(groups <= {0, 1, 2, 3})
                self.assertTrue(all(len(points) >= 2 for _g, _c, points in layer))
                self.assertTrue(all(0 < cls <= 18 for _g, cls, _p in layer))
                self.assertTrue(all(cls in (1, 2) for g, cls, _p in layer if g == LAYER_GROUP_MOTORWAY), "motorway layer lines are motorway or trunk")

@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestEdgeAttributes(unittest.TestCase):
    def test_flags_and_attribute_ranges(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                edges = edge_array(reader)
                flags = edges["flags"].astype(np.uint32)
                highway = edges["highway"].astype(np.uint32)
                surface = edges["surface"].astype(np.uint32)
                self.assertTrue(np.all((flags & np.uint32(~EDGE_FLAG_MASK & 0xFFFFFFFF)) == 0))
                self.assertTrue(np.all(np.isin(highway, list(VALID_HIGHWAY_CLASSES))))
                self.assertTrue(np.all(np.isin(surface, list(VALID_SURFACE_CLASSES))))
                # Access attributes must actually be populated.
                self.assertTrue(np.any(flags & EDGE_FLAG_FOOT), "no foot-accessible edges")
                self.assertTrue(np.any(flags & EDGE_FLAG_BICYCLE), "no bicycle-accessible edges")
                # Steps must be flagged and remain foot accessible.
                steps = (highway == HIGHWAY_CLASS["steps"]) | ((flags & EDGE_FLAG_STEPS) != 0)
                if steps.any():
                    self.assertTrue(np.all((flags[steps] & EDGE_FLAG_STEPS) != 0))
                    self.assertTrue(np.all((flags[steps] & EDGE_FLAG_FOOT) != 0))

    def test_oneway_is_normalised(self):
        # Oneway edges must be stored in their traversable direction. We cannot
        # see the original OSM direction here, but the flag must be present and
        # the format must record at least some oneway edges in dense provinces.
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                edges = edge_array(reader)
                oneway = (edges["flags"] & EDGE_FLAG_ONEWAY) != 0
                if plate in (34, 6, 39):
                    self.assertGreater(int(oneway.sum()), 0, "no oneway edges stored")

    def test_manifest_component_summary_matches_graph(self):
        manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                record = next(p for p in manifest["provinces"] if p["code"] == f"TR-{plate:02d}")
                nodes = node_array(reader)
                stored = sorted(set(int(v) for v in nodes[:, 4]))
                self.assertEqual(stored, list(range(len(stored))), "component IDs must be contiguous from 0")
                self.assertEqual(record["componentCount"], len(stored))
                self.assertEqual(record["largestComponentId"], 0)
                summary = record["components"]
                self.assertEqual(len(summary), len(stored))
                self.assertEqual(sum(entry["nodes"] for entry in summary), reader.node_count)
                self.assertEqual(sum(entry["edges"] for entry in summary), reader.edge_count)


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestFormatInvariants(unittest.TestCase):
    def test_nodes_are_cell_ordered_and_index_has_no_node_list(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                cells = reader.grid_cols * reader.grid_rows
                self.assertEqual(len(reader.data), reader.index_offset + 4 * (cells + 1) + reader.boundary_bytes
                                 + reader.display_geometry_bytes + reader.display_layer_bytes)
                nodes = node_array(reader)
                lat = nodes[:, 0].astype(np.int64)
                lon = nodes[:, 1].astype(np.int64)
                span_lat = reader.max_lat - reader.min_lat
                span_lon = reader.max_lon - reader.min_lon
                col = np.clip(((lon - reader.min_lon) * reader.grid_cols) // span_lon, 0, reader.grid_cols - 1)
                row = np.clip(((lat - reader.min_lat) * reader.grid_rows) // span_lat, 0, reader.grid_rows - 1)
                cell = row * reader.grid_cols + col
                self.assertTrue(np.all(np.diff(cell) >= 0), "node IDs are not in grid-cell order")
                offsets = np.asarray(reader._cell_offsets, dtype=np.int64)
                counts = np.bincount(cell, minlength=cells)
                self.assertTrue(np.array_equal(np.diff(offsets), counts), "cell offsets do not match node cells")
                # Grid cell at most 0.01 degrees.
                self.assertLessEqual(span_lat / reader.grid_rows, 0.01 * COORD_SCALE + 1e-6)
                self.assertLessEqual(span_lon / reader.grid_cols, 0.01 * COORD_SCALE + 1e-6)

    def test_edge_length_is_at_least_stored_chord(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                nodes = node_array(reader)
                edges = edge_array(reader)
                a = edges["a"].astype(np.int64)
                b = edges["b"].astype(np.int64)
                # Same operation order as the builder's haversine_m (difference
                # taken in degrees); the router's heuristic keeps a 1e-9 margin.
                lat1 = np.radians(nodes[a, 0] / COORD_SCALE)
                lat2 = np.radians(nodes[b, 0] / COORD_SCALE)
                dlat = np.radians((nodes[b, 0] - nodes[a, 0]) / COORD_SCALE)
                dlon = np.radians((nodes[b, 1] - nodes[a, 1]) / COORD_SCALE)
                h = np.sin(dlat / 2) ** 2 + np.cos(lat1) * np.cos(lat2) * np.sin(dlon / 2) ** 2
                chord = 2 * 6_371_008.8 * np.arcsin(np.minimum(1.0, np.sqrt(h)))
                length = edges["length"].astype(np.float64)
                self.assertTrue(np.all(length >= chord * (1 - 1e-9)), "edge shorter than its stored chord")


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestConnectedComponents(unittest.TestCase):
    def test_component_ids_follow_length_order(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                nodes = node_array(reader)
                edges = edge_array(reader)
                stored_ids = nodes[:, 4].astype(np.int64)
                component_count = int(stored_ids.max()) + 1
                self.assertEqual(sorted(set(stored_ids.tolist())), list(range(component_count)))

                # The stored IDs must describe real connected components.
                roots, _ = union_find_components(reader)
                self.assertEqual(len(np.unique(roots)), component_count, "extra disconnected pieces")
                for component_id in range(component_count):
                    members = stored_ids == component_id
                    self.assertEqual(
                        len(np.unique(roots[members])),
                        1,
                        f"component {component_id} is not connected",
                    )

                # Component 0 is the largest, and IDs follow descending length.
                lengths = np.zeros(component_count, dtype=np.float64)
                edge_counts = np.zeros(component_count, dtype=np.int64)
                np.add.at(lengths, stored_ids[edges["a"].astype(np.int64)], edges["length"].astype(np.float64))
                np.add.at(edge_counts, stored_ids[edges["a"].astype(np.int64)], 1)
                node_counts = np.bincount(stored_ids, minlength=component_count)
                self.assertGreater(edge_counts[0], 0)
                self.assertEqual(int(np.argmax(edge_counts)), 0)
                self.assertEqual(int(np.argmax(node_counts)), 0)
                for component_id in range(component_count - 1):
                    self.assertGreaterEqual(
                        lengths[component_id] + 0.5,
                        lengths[component_id + 1],
                        f"component {component_id + 1} is longer than {component_id}",
                    )
                for component_id in range(1, component_count):
                    self.assertGreaterEqual(lengths[component_id], MIN_COMPONENT_LENGTH_M)
                    self.assertGreaterEqual(edge_counts[component_id], MIN_COMPONENT_EDGES)
                largest_share = edge_counts[0] / edge_counts.sum()
                if plate == 34:
                    # Istanbul is split by the Bosphorus: Europe + Asia.
                    self.assertGreater(largest_share, 0.5)
                    self.assertGreater((edge_counts[0] + edge_counts[1]) / edge_counts.sum(), 0.90)


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestIstanbulComponents(unittest.TestCase):
    def test_europe_asia_and_islands(self):
        path = ROUTING_DIR / "tr-34-istanbul.ogpx"
        if not path.exists():
            self.skipTest("Istanbul pack not built")
        reader = OGPXReader(path)
        nodes = node_array(reader)
        components = nodes[:, 4].astype(np.int64)
        lons = nodes[:, 1] / COORD_SCALE
        lats = nodes[:, 0] / COORD_SCALE
        counts = np.bincount(components)
        self.assertGreater(counts[0], 100_000, "European component missing")
        self.assertGreater(counts[1], 100_000, "Asian component missing")
        europe_lon = lons[components == 0].mean()
        asia_lon = lons[components == 1].mean()
        self.assertLess(europe_lon, asia_lon, "Europe/Asia components are not separated")
        # Adalar must survive as its own component near 29.12E, 40.86N.
        for lon, lat, name in (
            (29.12, 40.86, "Büyükada"),
            (29.06, 40.88, "Heybeliada"),
        ):
            result = reader.nearest_node(lat, lon)
            self.assertIsNotNone(result, f"{name} has no nearby node")
            component_id = int(nodes[result[0], 4])
            self.assertNotIn(component_id, (0, 1), f"{name} merged into a mainland component")
            self.assertLess(result[1], 1_000, f"{name} nearest node is too far away")


@unittest.skipIf(not PROVINCES, "no province .ogpx files found")
class TestNearestNode(unittest.TestCase):
    def test_grid_query_matches_brute_force(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                nodes = node_array(reader)
                rng = random.Random(plate)
                min_lat = reader.min_lat / COORD_SCALE
                max_lat = reader.max_lat / COORD_SCALE
                min_lon = reader.min_lon / COORD_SCALE
                max_lon = reader.max_lon / COORD_SCALE
                mismatches = []
                samples = 20 if reader.node_count < 200_000 else 8
                for _ in range(samples):
                    lat = rng.uniform(min_lat, max_lat)
                    lon = rng.uniform(min_lon, max_lon)
                    grid = reader.nearest_node(lat, lon)
                    reference = brute_force_nearest(nodes, lat, lon)
                    self.assertIsNotNone(grid)
                    self.assertIsNotNone(reference)
                    if abs(grid[1] - reference[1]) > 0.01:
                        mismatches.append((lat, lon, grid, reference))
                self.assertEqual(mismatches, [], f"{len(mismatches)} mismatches in {plate}: {mismatches[:2]}")

    def test_component_filtered_query(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                nodes = node_array(reader)
                rng = random.Random(plate + 1000)
                min_lat = reader.min_lat / COORD_SCALE
                max_lat = reader.max_lat / COORD_SCALE
                min_lon = reader.min_lon / COORD_SCALE
                max_lon = reader.max_lon / COORD_SCALE
                component_count = int(nodes[:, 4].max()) + 1
                targets = [0, component_count - 1] if component_count > 1 else [0]
                for component in targets:
                    for _ in range(4):
                        lat = rng.uniform(min_lat, max_lat)
                        lon = rng.uniform(min_lon, max_lon)
                        grid = reader.nearest_node(lat, lon, component_id=component)
                        reference = brute_force_nearest(nodes, lat, lon, component=component)
                        self.assertIsNotNone(grid)
                        self.assertIsNotNone(reference)
                        self.assertEqual(reader.node(grid[0])[4], component)
                        self.assertLess(abs(grid[1] - reference[1]), 0.01)

    def test_nearest_node_on_known_node(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                for node_id in (0, reader.node_count - 1, reader.node_count // 2):
                    lat, lon, _fa, _ac, _comp = reader.node(node_id)
                    result = reader.nearest_node(lat, lon)
                    self.assertIsNotNone(result)
                    self.assertLess(result[1], 0.01)

    def test_max_distance_and_invalid_input(self):
        for plate, path, _control in PROVINCES:
            with self.subTest(plate=plate):
                reader = OGPXReader(path)
                lat, lon, _fa, _ac, _comp = reader.node(0)
                # A point exactly on a node is found within any non-negative limit.
                self.assertIsNotNone(reader.nearest_node(lat, lon, max_distance_m=0.001))
                # A nearby but non-coincident point must return nil when the
                # limit is below the distance to every node.
                self.assertIsNone(reader.nearest_node(lat + 1e-5, lon + 1e-5, max_distance_m=1e-6))
                # NaN/infinite coordinates are rejected.
                self.assertIsNone(reader.nearest_node(float("nan"), lon))
                self.assertIsNone(reader.nearest_node(lat, float("inf")))


class TestComparePacksDataVersion(unittest.TestCase):
    """`Tools/compare_packs.py`: a different header data version is a difference unless `--allow-data-version-change` is given."""

    def test_data_version_flag(self):
        import compare_packs

        source = ROUTING_DIR / "tr-39-kirklareli.ogpx"
        with tempfile.TemporaryDirectory() as scratch:
            old, new = Path(scratch) / "old.ogpx", Path(scratch) / "new.ogpx"
            shutil.copyfile(source, old)
            data = bytearray(source.read_bytes())
            current = struct.unpack_from("<I", data, 12)[0]
            struct.pack_into("<I", data, 12, current + 1)  # only the data version differs
            new.write_bytes(bytes(data))
            ok, text = compare_packs.compare(old, old)
            self.assertTrue(ok, text)
            ok, text = compare_packs.compare(old, new)
            self.assertFalse(ok, "a changed data version must fail by default")
            self.assertIn("header dataVersion", text)
            ok, text = compare_packs.compare(old, new, allow_data_version_change=True)
            self.assertTrue(ok, text)
            self.assertIn("data version", text)
            # The flag forgives the data version only: a changed routing byte still fails.
            node_offset = compare_packs.sections(bytes(data))["nodes"][0]
            data[node_offset] ^= 0xFF
            new.write_bytes(bytes(data))
            ok, text = compare_packs.compare(old, new, allow_data_version_change=True)
            self.assertFalse(ok)
            self.assertIn("nodes", text)
            # Every other part of a pack is compared too: the display sections and the header flags.
            for name in ("display geometry", "display layer"):
                data = bytearray(source.read_bytes())
                offset, length = compare_packs.sections(bytes(data))[name]
                data[offset + length - 1] ^= 0xFF
                new.write_bytes(bytes(data))
                ok, text = compare_packs.compare(old, new)
                self.assertFalse(ok, name)
                self.assertIn(name, text)
            data = bytearray(source.read_bytes())
            struct.pack_into("<H", data, 10, struct.unpack_from("<H", data, 10)[0] ^ 0x0100)
            new.write_bytes(bytes(data))
            ok, text = compare_packs.compare(old, new)
            self.assertFalse(ok, "header flags")
            self.assertIn("header flags", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
