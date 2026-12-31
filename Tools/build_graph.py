#!/usr/bin/env python3
"""
ÖppenGPX province graph builder.

Pipeline:
  1. Extract the province boundary relation from the national OSM PBF
     (boundary=administrative, admin_level=4).
  2. Validate the boundary, build a control polygon (raw / <=5 m) and a
     display polygon (20-50 m, topology preserving).
  3. osmium extract --polygon --strategy=complete_ways
  4. Filter walk/bike highways and split them at intersections.
  5. Simplify geometry FIRST (25 m), THEN clip to the province polygon.
  6. Keep the largest connected component plus components above threshold.
  7. Write a little-endian, memory-mappable .ogpx file + manifest (also the 3 m display geometry of every edge and the display
     layer of polylines that are drawn but never routed; the routing sections do not depend on them).

Only OSM is used as the boundary source. No geoBoundaries fallback.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import struct
import subprocess
import sys
import time
from collections import defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable

from shapely.geometry import (
    GeometryCollection,
    LineString,
    MultiLineString,
    MultiPolygon,
    Point,
    Polygon,
    mapping,
    shape,
)
from shapely.ops import transform, unary_union
from shapely.prepared import prep
from shapely.validation import make_valid

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

SCRIPT_VERSION = "1.5.0"
OGPX_FORMAT_VERSION = 6
OGPX_MAGIC = b"OGPX"
HEADER_SIZE = 128
# Stored coordinate resolution: 1e-6 degrees (~11 cm).
COORD_SCALE = 1_000_000
# Node identity/deduplication resolution. Keeping 1e-7 here preserves the
# exact node/edge structure while storage is quantised to
# 1e-6 degrees.
COORD_KEY_SCALE = 10_000_000

# Fixed record sizes.
NODE_RECORD_SIZE = 16   # latOffset u24, lonOffset u24, firstAdj u32, adjCount u32, componentId u16
EDGE_RECORD_SIZE = 21   # a u32, b u32, length f32, geomOffset u32, geomCount u16, flags u8, highwayClass u8, surface u8
ADJACENCY_RECORD_SIZE = 8   # edgeId u32, otherNode u32

# Variable-length geometry records. Only interior vertices are stored; edge
# endpoints come from the node table.
GEOMETRY_FIRST_SIZE = 6      # absolute uint24 pair from the province bbox
GEOMETRY_DELTA_SIZE = 4      # int16 delta pair
GEOMETRY_ESCAPE_SIZE = 10    # int16 marker + int32 delta pair
GEOMETRY_ESCAPE_MARKER = -32768
U24_MAX = (1 << 24) - 1

# Header flag bits.
HEADER_FLAG_EXTENDED_EDGES = 0x0001    # oneway/steps/surface present
HEADER_FLAG_COMPONENT_IDS = 0x0002     # node records carry componentId
HEADER_FLAG_FLAT_EDGES_IMPLICIT = 0x0004  # 2-point edges carry no geometry
HEADER_FLAG_INT16_GEOMETRY = 0x0008    # geometry uses int16 deltas + escape
HEADER_FLAG_CELL_ORDERED_NODES = 0x0010  # node IDs follow grid-cell order; no cellNodes array
HEADER_FLAG_BOUNDARY = 0x0020          # optional boundary section (control + display polygon) present
HEADER_FLAG_DISPLAY_GEOMETRY = 0x0040  # optional: display geometry of every edge (3 m, 4e-6 degree grid)
HEADER_FLAG_DISPLAY_LAYER = 0x0080     # optional: display-only polylines (motorway/trunk, access-rejected, dropped, border)
HEADER_FLAGS_REQUIRED = (
    HEADER_FLAG_EXTENDED_EDGES
    | HEADER_FLAG_COMPONENT_IDS
    | HEADER_FLAG_FLAT_EDGES_IMPLICIT
    | HEADER_FLAG_INT16_GEOMETRY
    | HEADER_FLAG_CELL_ORDERED_NODES
)

# Edge flag bits.
EDGE_FLAG_FOOT = 0x01
EDGE_FLAG_BICYCLE = 0x02
EDGE_FLAG_ONEWAY = 0x04   # traversable only from node A to node B
EDGE_FLAG_STEPS = 0x08    # highway=steps
EDGE_FLAG_ONEWAY_BICYCLE_EXCEPTION = 0x10  # oneway:bicycle=no / cycleway:opposite*

# Surface classes stored as one byte per edge. 0 means unknown/unspecified.
SURFACE_CLASS: dict[str, int] = {
    "unknown": 0,
    "paved": 1,
    "asphalt": 2,
    "chipseal": 3,
    "concrete": 4,
    "concrete:lanes": 5,
    "concrete:plates": 6,
    "paving_stones": 7,
    "sett": 8,
    "cobblestone": 9,
    "unhewn_cobblestone": 10,
    "compacted": 11,
    "fine_gravel": 12,
    "gravel": 13,
    "pebblestone": 14,
    "unpaved": 15,
    "dirt": 16,
    "earth": 17,
    "ground": 18,
    "grass": 19,
    "grass_paver": 20,
    "sand": 21,
    "mud": 22,
    "wood": 23,
    "metal": 24,
    "stepping_stones": 25,
    "woodchips": 26,
    "rock": 27,
    "clay": 28,
}
SURFACE_UNKNOWN = 0

SIMPLIFY_METERS = 25.0
# Display geometry: the same edges and layer lines simplified to 3 m, stored on a 4e-6 degree grid.
MAP_SIMPLIFY_METERS = 3.0
MAP_GRID_STEP = 4              # grid step in units of 1e-6 degrees (0.44 m north-south)
MAP_GRID_SCALE = COORD_SCALE // MAP_GRID_STEP   # grid units per degree: 250,000
DISPLAY_INDEX_BLOCK = 64       # one u32 byte offset per this many edges in the display geometry index
MAP_REMNANT_MIN_METERS = 2.0   # border remnants shorter than this are not stored
LAYER_GROUP_MOTORWAY = 0       # motorway / trunk and their links (never in the routing graph)
LAYER_GROUP_ACCESS = 1         # roads the access rules reject (access=no/private, neither foot nor bicycle)
LAYER_GROUP_DROPPED = 2        # edges of the components the pipeline drops
LAYER_GROUP_BORDER = 3         # road the simplify-then-clip step cut away at the province border
TRUNKISH_HIGHWAYS = {"motorway", "motorway_link", "trunk", "trunk_link"}
CONTROL_SIMPLIFY_METERS = 2.0
DISPLAY_SIMPLIFY_METERS = 30.0
AREA_DIFF_LIMIT = 0.005  # 0.5 %

GRID_CELL_DEGREES = 0.01  # ~1.1 km; of the measured cell sizes the fastest for nearest-node queries, with the smallest packs
MIN_COMPONENT_LENGTH_M = 5_000.0
MIN_COMPONENT_EDGES = 20
MIN_EDGE_LENGTH_M = 1.0

# Highway classes kept in the walk/bike graph. Motorway/trunk are excluded.
HIGHWAY_CLASS = {
    "motorway": 1,
    "trunk": 2,
    "primary": 3,
    "secondary": 4,
    "tertiary": 5,
    "residential": 6,
    "service": 7,
    "living_street": 8,
    "pedestrian": 9,
    "footway": 10,
    "path": 11,
    "cycleway": 12,
    "track": 13,
    "steps": 14,
    "bridleway": 15,
    "unclassified": 16,
    "road": 17,
    "corridor": 18,
}

EXCLUDED_HIGHWAYS = {
    "motorway",
    "motorway_link",
    "trunk",
    "trunk_link",
    "construction",
    "proposed",
    "raceway",
    "bus_guideway",
    "escape",
    "bus_stop",
    "rest_area",
    "services",
}

ALLOWED_HIGHWAYS = {
    "primary",
    "primary_link",
    "secondary",
    "secondary_link",
    "tertiary",
    "tertiary_link",
    "residential",
    "service",
    "living_street",
    "pedestrian",
    "footway",
    "path",
    "cycleway",
    "track",
    "steps",
    "bridleway",
    "unclassified",
    "road",
    "corridor",
}

FOOT_YES = {"yes", "designated", "permissive", "destination"}
BIKE_YES = {"yes", "designated", "permissive", "destination"}
ACCESS_NO = {"no", "private"}

# Optional lossy reduction (only used when the size budget requires it).
DROPPED_SERVICE_SUBTYPES = {"driveway", "parking_aisle", "drive-through", "emergency_access"}

# 81 Turkish provinces (plate, Turkish name, English name).
PROVINCES: dict[int, tuple[str, str]] = {
    1: ("Adana", "Adana"),
    2: ("Adıyaman", "Adiyaman"),
    3: ("Afyonkarahisar", "Afyonkarahisar"),
    4: ("Ağrı", "Agri"),
    5: ("Amasya", "Amasya"),
    6: ("Ankara", "Ankara"),
    7: ("Antalya", "Antalya"),
    8: ("Artvin", "Artvin"),
    9: ("Aydın", "Aydin"),
    10: ("Balıkesir", "Balikesir"),
    11: ("Bilecik", "Bilecik"),
    12: ("Bingöl", "Bingol"),
    13: ("Bitlis", "Bitlis"),
    14: ("Bolu", "Bolu"),
    15: ("Burdur", "Burdur"),
    16: ("Bursa", "Bursa"),
    17: ("Çanakkale", "Canakkale"),
    18: ("Çankırı", "Cankiri"),
    19: ("Çorum", "Corum"),
    20: ("Denizli", "Denizli"),
    21: ("Diyarbakır", "Diyarbakir"),
    22: ("Edirne", "Edirne"),
    23: ("Elazığ", "Elazig"),
    24: ("Erzincan", "Erzincan"),
    25: ("Erzurum", "Erzurum"),
    26: ("Eskişehir", "Eskisehir"),
    27: ("Gaziantep", "Gaziantep"),
    28: ("Giresun", "Giresun"),
    29: ("Gümüşhane", "Gumushane"),
    30: ("Hakkâri", "Hakkari"),
    31: ("Hatay", "Hatay"),
    32: ("Isparta", "Isparta"),
    33: ("Mersin", "Mersin"),
    34: ("İstanbul", "Istanbul"),
    35: ("İzmir", "Izmir"),
    36: ("Kars", "Kars"),
    37: ("Kastamonu", "Kastamonu"),
    38: ("Kayseri", "Kayseri"),
    39: ("Kırklareli", "Kirklareli"),
    40: ("Kırşehir", "Kirsehir"),
    41: ("Kocaeli", "Kocaeli"),
    42: ("Konya", "Konya"),
    43: ("Kütahya", "Kutahya"),
    44: ("Malatya", "Malatya"),
    45: ("Manisa", "Manisa"),
    46: ("Kahramanmaraş", "Kahramanmaras"),
    47: ("Mardin", "Mardin"),
    48: ("Muğla", "Mugla"),
    49: ("Muş", "Mus"),
    50: ("Nevşehir", "Nevsehir"),
    51: ("Niğde", "Nigde"),
    52: ("Ordu", "Ordu"),
    53: ("Rize", "Rize"),
    54: ("Sakarya", "Sakarya"),
    55: ("Samsun", "Samsun"),
    56: ("Siirt", "Siirt"),
    57: ("Sinop", "Sinop"),
    58: ("Sivas", "Sivas"),
    59: ("Tekirdağ", "Tekirdag"),
    60: ("Tokat", "Tokat"),
    61: ("Trabzon", "Trabzon"),
    62: ("Tunceli", "Tunceli"),
    63: ("Şanlıurfa", "Sanliurfa"),
    64: ("Uşak", "Usak"),
    65: ("Van", "Van"),
    66: ("Yozgat", "Yozgat"),
    67: ("Zonguldak", "Zonguldak"),
    68: ("Aksaray", "Aksaray"),
    69: ("Bayburt", "Bayburt"),
    70: ("Karaman", "Karaman"),
    71: ("Kırıkkale", "Kirikkale"),
    72: ("Batman", "Batman"),
    73: ("Şırnak", "Sirnak"),
    74: ("Bartın", "Bartin"),
    75: ("Ardahan", "Ardahan"),
    76: ("Iğdır", "Igdir"),
    77: ("Yalova", "Yalova"),
    78: ("Karabük", "Karabuk"),
    79: ("Kilis", "Kilis"),
    80: ("Osmaniye", "Osmaniye"),
    81: ("Düzce", "Duzce"),
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------


def now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def run(cmd: list[str], *, quiet: bool = False) -> float:
    if not quiet:
        print("  $", " ".join(cmd), flush=True)
    started = time.perf_counter()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    elapsed = time.perf_counter() - started
    if proc.returncode != 0:
        print(proc.stdout)
        print(proc.stderr, file=sys.stderr)
        raise RuntimeError(f"command failed ({proc.returncode}): {' '.join(cmd)}")
    return elapsed


def haversine_m(a: tuple[float, float], b: tuple[float, float]) -> float:
    """Distance in metres between (lon, lat) tuples."""
    lon1, lat1 = a
    lon2, lat2 = b
    r = 6_371_008.8
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    h = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(h)))


def polyline_length_m(coords: Iterable[tuple[float, float]]) -> float:
    pts = list(coords)
    return sum(haversine_m(pts[i], pts[i + 1]) for i in range(len(pts) - 1))


def get_prop(props: dict[str, Any], key: str) -> Any:
    return props.get("@" + key, props.get(key))


def tag(props: dict[str, Any], key: str) -> str:
    value = props.get(key)
    return str(value).strip().lower() if value is not None else ""


def polygon_parts(geom: Any) -> list[Polygon]:
    if isinstance(geom, Polygon):
        return [geom]
    if isinstance(geom, MultiPolygon):
        return list(geom.geoms)
    if isinstance(geom, GeometryCollection):
        parts: list[Polygon] = []
        for g in geom.geoms:
            parts.extend(polygon_parts(g))
        return parts
    return []


def ensure_polygonal(geom: Any) -> Polygon | MultiPolygon:
    parts = polygon_parts(geom)
    if not parts:
        raise ValueError("geometry does not contain a polygon")
    merged = unary_union(parts)
    if isinstance(merged, (Polygon, MultiPolygon)):
        return merged
    raise ValueError(f"unexpected merged geometry: {merged.geom_type}")


# ---------------------------------------------------------------------------
# Local metric projection (equirectangular, accurate at province scale)
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class LocalProjection:
    lon0: float
    lat0: float
    kx: float
    ky: float

    @classmethod
    def from_bounds(cls, min_lon: float, min_lat: float, max_lon: float, max_lat: float) -> "LocalProjection":
        lat0 = (min_lat + max_lat) / 2.0
        lon0 = (min_lon + max_lon) / 2.0
        kx = 111_320.0 * math.cos(math.radians(lat0))
        ky = 110_574.0
        return cls(lon0=lon0, lat0=lat0, kx=kx, ky=ky)

    def project(self, lon: float, lat: float) -> tuple[float, float]:
        return ((lon - self.lon0) * self.kx, (lat - self.lat0) * self.ky)

    def unproject(self, x: float, y: float) -> tuple[float, float]:
        return (self.lon0 + x / self.kx, self.lat0 + y / self.ky)

    def project_geom(self, geom: Any) -> Any:
        return transform(self.project, geom)

    def unproject_geom(self, geom: Any) -> Any:
        return transform(self.unproject, geom)


# ---------------------------------------------------------------------------
# Boundary extraction and validation
# ---------------------------------------------------------------------------


def extract_admin4_geojson(pbf: Path, work: Path, measurements: dict[str, float]) -> Path:
    admin_pbf = work / "admin4.osm.pbf"
    admin_geojson = work / "admin4.geojson"
    measurements["boundary_filter_s"] = run(
        ["osmium", "tags-filter", str(pbf), "r/admin_level=4", "-o", str(admin_pbf), "-O", "--progress"]
    )
    measurements["boundary_export_s"] = run(
        [
            "osmium",
            "export",
            str(admin_pbf),
            "--geometry-types=polygon",
            "-f",
            "geojson",
            "-a",
            "type,id",
            "-o",
            str(admin_geojson),
            "-O",
        ]
    )
    return admin_geojson


def load_province_boundary(admin_geojson: Path, plate: int) -> tuple[Any, dict[str, Any]]:
    name_tr, name_en = PROVINCES[plate]
    iso = f"TR-{plate:02d}"
    data = json.loads(admin_geojson.read_text(encoding="utf-8"))
    features = data.get("features", [])
    candidates: list[dict[str, Any]] = []
    for feature in features:
        props = feature.get("properties") or {}
        geom_type = get_prop(props, "type")
        if geom_type not in (None, "relation", "way"):
            continue
        names = {
            str(props.get("name", "")).strip(),
            str(props.get("name:tr", "")).strip(),
            str(props.get("name:en", "")).strip(),
        }
        refs = {
            str(props.get("ISO3166-2", "")).strip().upper(),
            str(props.get("ref", "")).strip(),
        }
        if name_tr in names or name_en in names or iso in refs or str(plate) in refs:
            candidates.append(feature)
    if not candidates:
        available = sorted(
            {
                str((f.get("properties") or {}).get("name", ""))
                for f in features
                if get_prop(f.get("properties") or {}, "type") == "relation"
            }
        )
        raise RuntimeError(
            f"province relation not found for {name_tr} ({iso}). "
            f"Available admin_level=4 relations: {available}"
        )
    # Prefer an exact ISO match, then an exact name match.
    def score(feature: dict[str, Any]) -> int:
        props = feature.get("properties") or {}
        refs = {
            str(props.get("ISO3166-2", "")).strip().upper(),
            str(props.get("ref", "")).strip(),
        }
        names = {str(props.get("name", "")).strip()}
        s = 0
        if iso in refs:
            s += 4
        if str(plate) in refs:
            s += 2
        if name_tr in names:
            s += 2
        return s

    feature = max(candidates, key=score)
    props = feature.get("properties") or {}
    geom = shape(feature["geometry"])
    return geom, props


def validate_and_simplify_boundary(
    raw_geom: Any,
    work: Path,
    plate: int,
    measurements: dict[str, float],
    slug: str,
) -> tuple[Polygon | MultiPolygon, Polygon | MultiPolygon, dict[str, Any]]:
    was_valid = bool(raw_geom.is_valid)
    if not was_valid:
        raw_geom = ensure_polygonal(make_valid(raw_geom))
    else:
        raw_geom = ensure_polygonal(raw_geom)

    min_lon, min_lat, max_lon, max_lat = raw_geom.bounds
    proj = LocalProjection.from_bounds(min_lon, min_lat, max_lon, max_lat)
    projected = proj.project_geom(raw_geom)

    started = time.perf_counter()
    control_proj = projected.simplify(CONTROL_SIMPLIFY_METERS, preserve_topology=True)
    display_proj = projected.simplify(DISPLAY_SIMPLIFY_METERS, preserve_topology=True)
    measurements["boundary_simplify_s"] = time.perf_counter() - started

    control = ensure_polygonal(proj.unproject_geom(control_proj))
    display = ensure_polygonal(proj.unproject_geom(display_proj))

    control_area = control_proj.area
    display_area = display_proj.area
    area_diff = abs(control_area - display_area) / control_area if control_area else 1.0
    if area_diff >= AREA_DIFF_LIMIT:
        raise RuntimeError(
            f"display polygon area differs by {area_diff:.4%} "
            f"(limit {AREA_DIFF_LIMIT:.2%})"
        )
    if not control.is_valid or not display.is_valid:
        raise RuntimeError("simplified boundary is not valid")

    (work / f"{slug}-control.geojson").write_text(
        json.dumps({"type": "Feature", "properties": {"name": PROVINCES[plate][0]}, "geometry": mapping(control)}),
        encoding="utf-8",
    )
    (work / f"{slug}-display.geojson").write_text(
        json.dumps({"type": "Feature", "properties": {"name": PROVINCES[plate][0]}, "geometry": mapping(display)}),
        encoding="utf-8",
    )

    info = {
        "raw_valid": was_valid,
        "control_valid": bool(control.is_valid),
        "display_valid": bool(display.is_valid),
        "control_vertices": _count_vertices(control),
        "display_vertices": _count_vertices(display),
        "control_area_km2": control_area / 1_000_000.0,
        "display_area_km2": display_area / 1_000_000.0,
        "area_diff_percent": area_diff * 100.0,
        "is_multipolygon": control.geom_type == "MultiPolygon",
        "part_count": len(polygon_parts(control)),
    }
    return control, display, info


def _count_vertices(geom: Any) -> int:
    if isinstance(geom, Polygon):
        return len(geom.exterior.coords) + sum(len(r.coords) for r in geom.interiors)
    if isinstance(geom, MultiPolygon):
        return sum(_count_vertices(p) for p in geom.geoms)
    return 0


# ---------------------------------------------------------------------------
# Highway graph construction
# ---------------------------------------------------------------------------


@dataclass
class Way:
    way_id: int
    node_ids: list[int]
    coords: list[tuple[float, float]]  # (lon, lat), normalised to travel direction
    highway: str
    foot: bool
    bike: bool
    oneway: bool
    steps: bool
    oneway_bicycle_exception: bool
    surface: int
    highway_class: int


@dataclass
class Edge:
    a: int
    b: int
    length_m: float
    flags: int
    highway_class: int
    surface: int
    geometry: list[tuple[float, float]]  # (lon, lat), oriented a -> b
    # The same edge at 3 m (lon, lat, oriented a -> b, first and last vertex are the edge's end points), or
    # None when the edge has none (it is then drawn from `geometry`).
    display: list[tuple[float, float]] | None = None


@dataclass
class LayerLine:
    group: int                              # LAYER_GROUP_*
    highway_class: int
    coords: list[tuple[float, float]]       # (lon, lat), all vertices


@dataclass
class Segment:
    coords: list[tuple[float, float]]  # (lon, lat)
    foot: bool
    bike: bool
    oneway: bool
    steps: bool
    oneway_bicycle_exception: bool
    surface: int
    highway_class: int
    way_id: int


@dataclass
class Graph:
    nodes: list[tuple[float, float]] = field(default_factory=list)  # (lon, lat)
    edges: list[Edge] = field(default_factory=list)
    # Parallel to `nodes`; component 0 is the largest retained component.
    component_ids: list[int] = field(default_factory=list)
    # Display-only polylines (not part of the routing graph).
    layer: list[LayerLine] = field(default_factory=list)

    def node_index(self, coord: tuple[float, float], index: dict[tuple[int, int], int]) -> int:
        key = coord_key(coord)
        idx = index.get(key)
        if idx is None:
            idx = len(self.nodes)
            index[key] = idx
            self.nodes.append(coord)
        return idx


def coord_key(coord: tuple[float, float]) -> tuple[int, int]:
    lon, lat = coord
    return (round(lon * COORD_KEY_SCALE), round(lat * COORD_KEY_SCALE))


def highway_class_of(highway: str) -> int:
    """Map a highway tag (including *_link variants) to its stored class."""
    value = HIGHWAY_CLASS.get(highway)
    if value is None and highway.endswith("_link"):
        value = HIGHWAY_CLASS.get(highway[: -len("_link")], 0)
    return value or 0


def surface_class(props: dict[str, Any]) -> int:
    value = tag(props, "surface")
    return SURFACE_CLASS.get(value, SURFACE_UNKNOWN)


def edge_attributes(props: dict[str, Any], highway: str) -> tuple[bool, bool, bool, bool, bool, int] | None:
    """Return (foot, bike, oneway, steps, onewayBicycleException, surface)."""
    access = tag(props, "access")
    foot_tag = tag(props, "foot")
    bike_tag = tag(props, "bicycle")
    if access in ACCESS_NO and foot_tag not in FOOT_YES and bike_tag not in BIKE_YES:
        return None
    foot = foot_tag not in {"no", "private"}
    bike = bike_tag not in {"no", "private"}
    if highway == "steps":
        bike = bike_tag in BIKE_YES
    elif highway in {"footway", "pedestrian", "corridor"}:
        bike = bike_tag in BIKE_YES
    if not foot and not bike:
        return None

    oneway_tag = tag(props, "oneway")
    junction = tag(props, "junction")
    if oneway_tag in {"yes", "true", "1"}:
        oneway = True
    elif oneway_tag in {"no", "false", "0"}:
        oneway = False
    elif junction in {"roundabout", "circular"}:
        oneway = True
    else:
        oneway = False

    # Bicycles may legally ride against a oneway when explicitly tagged.
    oneway_bicycle = tag(props, "oneway:bicycle")
    cycleway_tags = [
        tag(props, "cycleway"),
        tag(props, "cycleway:left"),
        tag(props, "cycleway:right"),
        tag(props, "cycleway:both"),
    ]
    oneway_bicycle_exception = oneway and (
        oneway_bicycle in {"no", "false", "0"}
        or any(value.startswith("opposite") for value in cycleway_tags)
    )

    steps = highway == "steps"
    return foot, bike, oneway, steps, oneway_bicycle_exception, surface_class(props)


def parse_highway_geojson(
    geojson: Path,
    drop_service_subtypes: bool = False,
    layer_ways: list[tuple[int, Way]] | None = None,
) -> tuple[list[Way], dict[str, int]]:
    """Ways of the routing graph. `layer_ways`, when given, also receives the ways that only the display layer draws:
    (LAYER_GROUP_MOTORWAY, way) for motorway/trunk and their links, (LAYER_GROUP_ACCESS, way) for an allowed road class that the
    access rules reject. The routing result does not depend on it."""
    data = json.loads(geojson.read_text(encoding="utf-8"))
    features = data.get("features", [])
    stats = {
        "features": len(features),
        "highway_ways": 0,
        "skipped_highway": 0,
        "skipped_access": 0,
        "skipped_service_subtype": 0,
        "skipped_geometry": 0,
        "kept_ways": 0,
        "oneway_ways": 0,
        "oneway_bicycle_exception_ways": 0,
        "steps_ways": 0,
        "surface_known_ways": 0,
    }
    ways: list[Way] = []
    for feature in features:
        props = feature.get("properties") or {}
        if get_prop(props, "type") != "way":
            continue
        highway = tag(props, "highway")
        if not highway:
            continue
        stats["highway_ways"] += 1
        layer_group: int | None = None
        if highway not in ALLOWED_HIGHWAYS or highway in EXCLUDED_HIGHWAYS:
            stats["skipped_highway"] += 1
            if layer_ways is not None and highway in TRUNKISH_HIGHWAYS:
                layer_group = LAYER_GROUP_MOTORWAY
            else:
                continue
            attributes = None
        else:
            if drop_service_subtypes and highway == "service" and tag(props, "service") in DROPPED_SERVICE_SUBTYPES:
                stats["skipped_service_subtype"] += 1
                continue
            attributes = edge_attributes(props, highway)
            if attributes is None:
                stats["skipped_access"] += 1
                if layer_ways is None:
                    continue
                layer_group = LAYER_GROUP_ACCESS
        node_ids = get_prop(props, "way_nodes")
        geom = feature.get("geometry") or {}
        if geom.get("type") != "LineString" or not node_ids:
            stats["skipped_geometry"] += 1
            continue
        coords = [(float(c[0]), float(c[1])) for c in geom.get("coordinates", [])]
        node_ids = [int(n) for n in node_ids]
        if len(coords) != len(node_ids) or len(coords) < 2:
            stats["skipped_geometry"] += 1
            continue
        if layer_group is not None:
            # Display only: the way is drawn, never routed on (no node ids, no access attributes needed).
            layer_ways.append((layer_group, Way(
                way_id=int(get_prop(props, "id") or 0), node_ids=node_ids, coords=coords, highway=highway, foot=False, bike=False,
                oneway=False, steps=False, oneway_bicycle_exception=False, surface=SURFACE_UNKNOWN,
                highway_class=highway_class_of(highway))))
            continue
        foot, bike, oneway, steps, oneway_bicycle_exception, surface = attributes
        # Normalise oneway=-1 so the stored direction is always a -> b.
        if tag(props, "oneway") in {"-1", "reverse"}:
            coords.reverse()
            node_ids.reverse()
            oneway = True
        ways.append(
            Way(
                way_id=int(get_prop(props, "id") or 0),
                node_ids=node_ids,
                coords=coords,
                highway=highway,
                foot=foot,
                bike=bike,
                oneway=oneway,
                steps=steps,
                oneway_bicycle_exception=oneway_bicycle_exception,
                surface=surface,
                highway_class=highway_class_of(highway),
            )
        )
        if oneway:
            stats["oneway_ways"] += 1
        if oneway_bicycle_exception:
            stats["oneway_bicycle_exception_ways"] += 1
        if steps:
            stats["steps_ways"] += 1
        if surface != SURFACE_UNKNOWN:
            stats["surface_known_ways"] += 1
        stats["kept_ways"] += 1
    return ways, stats


def split_ways_at_intersections(ways: list[Way]) -> list[Segment]:
    """Split ways at shared nodes and return directed segments."""
    way_count: dict[int, int] = defaultdict(int)
    for way in ways:
        for node_id in set(way.node_ids):
            way_count[node_id] += 1

    segments: list[Segment] = []
    for way in ways:
        n = len(way.node_ids)
        occurrence: dict[int, int] = defaultdict(int)
        for node_id in way.node_ids:
            occurrence[node_id] += 1
        split_indices = {0, n - 1}
        for i, node_id in enumerate(way.node_ids):
            if way_count[node_id] >= 2 or occurrence[node_id] > 1:
                split_indices.add(i)
        ordered = sorted(split_indices)
        for start, end in zip(ordered, ordered[1:]):
            if end <= start:
                continue
            coords = way.coords[start : end + 1]
            if len(coords) < 2:
                continue
            segments.append(
                Segment(
                    coords=coords,
                    foot=way.foot,
                    bike=way.bike,
                    oneway=way.oneway,
                    steps=way.steps,
                    oneway_bicycle_exception=way.oneway_bicycle_exception,
                    surface=way.surface,
                    highway_class=way.highway_class,
                    way_id=way.way_id,
                )
            )
    return segments


def clip_to_polygon(line: LineString, polygon_proj: Any, prepared_polygon: Any) -> list[LineString]:
    """The parts of `line` inside the (projected) polygon, as `simplify_and_clip` clips them."""
    if prepared_polygon.contains(line):
        return [line]
    if prepared_polygon.disjoint(line):
        return []
    clipped = line.intersection(polygon_proj)
    if isinstance(clipped, LineString):
        return [clipped]
    if isinstance(clipped, MultiLineString):
        return list(clipped.geoms)
    if isinstance(clipped, GeometryCollection):
        return [g for g in clipped.geoms if isinstance(g, LineString)]
    return []


def _chord_parameter(a: tuple[float, float], b: tuple[float, float], p: tuple[float, float]) -> float:
    """Position of the projection of `p` on the chord a -> b (0 at a, 1 at b)."""
    dx, dy = b[0] - a[0], b[1] - a[1]
    length2 = dx * dx + dy * dy
    return ((p[0] - a[0]) * dx + (p[1] - a[1]) * dy) / length2 if length2 > 0 else 0.0


def _point_chord_distance2(a: tuple[float, float], b: tuple[float, float], p: tuple[float, float]) -> float:
    t = min(1.0, max(0.0, _chord_parameter(a, b, p)))
    x, y = a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1])
    return (p[0] - x) ** 2 + (p[1] - y) ** 2


def nested_vertex_map(coarse: list[tuple[float, float]], fine: list[tuple[float, float]]) -> list[int] | None:
    """For every vertex of the coarse simplification its index in the fine one (Douglas-Peucker output is a subset of the
    input, so the coarse vertices are a subsequence of the fine ones). None when they are not nested."""
    result: list[int] = []
    j = 0
    for vertex in coarse:
        while j < len(fine) and fine[j] != vertex:
            j += 1
        if j == len(fine):
            return None
        result.append(j)
        j += 1
    return result


def display_part(
    coarse: list[tuple[float, float]],
    fine: list[tuple[float, float]],
    fine_index: list[int],
    part: list[tuple[float, float]],
) -> list[tuple[float, float]] | None:
    """The display (fine) line of one routing part.

    `part` is a piece of the coarse (25 m) line clipped to the province, in the coarse line's direction: its first and last
    point are either the line's own ends or clip points on one of its chords, its other points are coarse vertices. The fine line
    only adds vertices *between* coarse vertices (nested simplification), so the display line is the part with every chord replaced
    by the fine vertices of that chord; at a clip point the fine vertices on the cut-off side of it are left out. The first and last
    point stay the part's own (the routing edge's end points). None when the part cannot be located on the coarse line."""
    count = len(part)
    c0, c1 = part[0], part[-1]
    if count >= 3:
        # The part's interior points are consecutive coarse vertices starting at `first` (the part's second point).
        first = next((k for k, vertex in enumerate(coarse)
                      if vertex == part[1] and k >= 1 and k + count - 3 <= len(coarse) - 2
                      and all(coarse[k + i] == part[1 + i] for i in range(count - 2))), None)
        if first is None:
            return None
        chord_start, chord_end = first - 1, first + count - 3
    else:
        midpoint = ((c0[0] + c1[0]) / 2, (c0[1] + c1[1]) / 2)
        best = min(range(len(coarse) - 1), key=lambda k: _point_chord_distance2(coarse[k], coarse[k + 1], midpoint), default=None)
        if best is None:
            return None
        chord_start = chord_end = best

    def detail(chord: int) -> list[tuple[float, float]]:
        return fine[fine_index[chord] + 1 : fine_index[chord + 1]]

    def window(chord: int, low: float, high: float) -> list[tuple[float, float]]:
        a, b = coarse[chord], coarse[chord + 1]
        return [w for w in detail(chord) if low < _chord_parameter(a, b, w) < high]

    start_is_vertex = c0 == coarse[chord_start]
    end_is_vertex = c1 == coarse[chord_end + 1]
    out: list[tuple[float, float]] = [c0]
    if chord_start == chord_end:
        a, b = coarse[chord_start], coarse[chord_start + 1]
        low = -math.inf if start_is_vertex else _chord_parameter(a, b, c0)
        high = math.inf if end_is_vertex else _chord_parameter(a, b, c1)
        out += window(chord_start, low, high)
    else:
        a, b = coarse[chord_start], coarse[chord_start + 1]
        out += detail(chord_start) if start_is_vertex else window(chord_start, _chord_parameter(a, b, c0), math.inf)
        for chord in range(chord_start + 1, chord_end + 1):
            out.append(coarse[chord])
            if chord < chord_end or end_is_vertex:
                out += detail(chord)
            else:
                out += window(chord, -math.inf, _chord_parameter(coarse[chord], coarse[chord + 1], c1))
    out.append(c1)
    return out


def simplify_and_clip(
    segments: list[Segment],
    control_polygon: Polygon | MultiPolygon,
    proj: LocalProjection,
    measurements: dict[str, float],
    simplify_meters: float = SIMPLIFY_METERS,
    display_meters: float = 0.0,
) -> Graph:
    """Simplify every segment, clip it to the province, and make the routing edges.

    With `display_meters` > 0 every edge also gets its display line (`Edge.display`: the same edge at that tolerance, from the
    same node pair and clipped at the same points), and `Graph.layer` receives the pieces of road that the routing edges leave out
    at the province border (group `LAYER_GROUP_BORDER`: simplify-then-clip at the routing tolerance cuts chords that leave the polygon
    even where the road itself lies inside). The routing edges are identical with and without `display_meters`."""
    polygon_proj = proj.project_geom(control_polygon)
    prepared_polygon = prep(polygon_proj)
    graph = Graph()
    node_index: dict[tuple[int, int], int] = {}
    simplify_time = 0.0
    clip_time = 0.0
    display_time = 0.0
    kept_segments = 0
    dropped_parts = 0
    reversed_parts = 0
    display_edges = 0
    display_fallbacks = 0
    border_remnants = 0

    for segment in segments:
        projected = LineString([proj.project(lon, lat) for lon, lat in segment.coords])
        t0 = time.perf_counter()
        simplified = projected.simplify(simplify_meters, preserve_topology=False)
        simplify_time += time.perf_counter() - t0
        if simplified.is_empty:
            continue
        t0 = time.perf_counter()
        if prepared_polygon.contains(simplified):
            parts = [simplified]
        elif prepared_polygon.disjoint(simplified):
            parts = []
        else:
            clipped = simplified.intersection(polygon_proj)
            parts = []
            if isinstance(clipped, LineString):
                parts = [clipped]
            elif isinstance(clipped, MultiLineString):
                parts = list(clipped.geoms)
            elif isinstance(clipped, GeometryCollection):
                parts = [g for g in clipped.geoms if isinstance(g, LineString)]
        clip_time += time.perf_counter() - t0

        # Display line of the segment.
        fine_line: LineString | None = None
        fine_coords: list[tuple[float, float]] = []
        coarse_coords: list[tuple[float, float]] = []
        fine_index: list[int] | None = None
        if display_meters > 0:
            t0 = time.perf_counter()
            fine_line = projected.simplify(display_meters, preserve_topology=False)
            if not fine_line.is_empty:
                fine_coords = list(fine_line.coords)
                coarse_coords = list(simplified.coords)
                fine_index = nested_vertex_map(coarse_coords, fine_coords)
            display_time += time.perf_counter() - t0
        covered: list[LineString] = []
        whole_segment_inside = len(parts) == 1 and parts[0] is simplified

        simplified_start = simplified.coords[0]
        simplified_end = simplified.coords[-1]
        for part in parts:
            if part.length < MIN_EDGE_LENGTH_M:
                dropped_parts += 1
                continue
            part_coords = list(part.coords)
            source_coords = list(part_coords)
            # Keep a -> b orientation consistent with the source way so the
            # oneway flag stays meaningful after clipping.
            d_start = (part_coords[0][0] - simplified_start[0]) ** 2 + (part_coords[0][1] - simplified_start[1]) ** 2
            d_end = (part_coords[0][0] - simplified_end[0]) ** 2 + (part_coords[0][1] - simplified_end[1]) ** 2
            part_reversed = d_end < d_start
            if part_reversed:
                part_coords.reverse()
                reversed_parts += 1
            lonlat = [proj.unproject(x, y) for x, y in part_coords]
            # Remove consecutive duplicate coordinates.
            cleaned: list[tuple[float, float]] = []
            for c in lonlat:
                if not cleaned or coord_key(cleaned[-1]) != coord_key(c):
                    cleaned.append(c)
            if len(cleaned) < 2:
                dropped_parts += 1
                continue
            a = graph.node_index(cleaned[0], node_index)
            b = graph.node_index(cleaned[-1], node_index)
            flags = 0
            if segment.foot:
                flags |= EDGE_FLAG_FOOT
            if segment.bike:
                flags |= EDGE_FLAG_BICYCLE
            if segment.oneway:
                flags |= EDGE_FLAG_ONEWAY
            if segment.steps:
                flags |= EDGE_FLAG_STEPS
            if segment.oneway_bicycle_exception:
                flags |= EDGE_FLAG_ONEWAY_BICYCLE_EXCEPTION

            display: list[tuple[float, float]] | None = None
            if display_meters > 0:
                t0 = time.perf_counter()
                fine_part: list[tuple[float, float]] | None = None
                if fine_index is not None:
                    if whole_segment_inside:
                        fine_part = fine_coords
                    else:
                        fine_part = display_part(coarse_coords, fine_coords, fine_index, list(source_coords))
                        if fine_part is not None and part_reversed:
                            fine_part = fine_part[::-1]
                if fine_part is not None:
                    if whole_segment_inside and part_reversed:
                        fine_part = fine_part[::-1]
                    display = []
                    for x, y in fine_part:
                        c = proj.unproject(x, y)
                        if not display or coord_key(display[-1]) != coord_key(c):
                            display.append(c)
                    # The end points are the routing edge's own.
                    display[0] = cleaned[0]
                    display[-1] = cleaned[-1]
                    if len(display) < 2:
                        display = None
                if display is None:
                    display_fallbacks += 1
                else:
                    display_edges += 1
                    covered.append(LineString([proj.project(lon, lat) for lon, lat in display]))
                display_time += time.perf_counter() - t0
            graph.edges.append(
                Edge(
                    a=a,
                    b=b,
                    length_m=polyline_length_m(cleaned),
                    flags=flags,
                    highway_class=segment.highway_class,
                    surface=segment.surface,
                    geometry=cleaned,
                    display=display,
                )
            )
            kept_segments += 1

        # Road the routing edges leave out: the display line clipped to the province, minus what the edges' display lines cover.
        if display_meters > 0 and fine_index is not None and not whole_segment_inside:
            t0 = time.perf_counter()
            fine_parts = clip_to_polygon(fine_line, polygon_proj, prepared_polygon)
            if fine_parts:
                covered_area = unary_union(covered).buffer(1.0) if covered else None
                for fine_part_line in fine_parts:
                    pieces = [fine_part_line] if covered_area is None else _line_pieces(fine_part_line.difference(covered_area))
                    for piece in pieces:
                        if piece.length < MAP_REMNANT_MIN_METERS:
                            continue
                        coords = [proj.unproject(x, y) for x, y in piece.coords]
                        graph.layer.append(LayerLine(LAYER_GROUP_BORDER, segment.highway_class, coords))
                        border_remnants += 1
            display_time += time.perf_counter() - t0

    measurements["simplify_s"] = simplify_time
    measurements["clip_s"] = clip_time
    measurements["kept_edge_parts"] = kept_segments
    measurements["dropped_edge_parts"] = dropped_parts
    measurements["reversed_edge_parts"] = reversed_parts
    if display_meters > 0:
        measurements["display_s"] = display_time
        measurements["display_edges"] = display_edges
        measurements["display_fallback_edges"] = display_fallbacks
        measurements["display_border_remnants"] = border_remnants
    return graph


def _line_pieces(geometry: Any) -> list[LineString]:
    if isinstance(geometry, LineString):
        return [] if geometry.is_empty else [geometry]
    if isinstance(geometry, (MultiLineString, GeometryCollection)):
        return [g for g in geometry.geoms if isinstance(g, LineString) and not g.is_empty]
    return []


def layer_lines_from_ways(
    layer_ways: list[tuple[int, Way]],
    control_polygon: Polygon | MultiPolygon,
    proj: LocalProjection,
    display_meters: float = MAP_SIMPLIFY_METERS,
) -> list[LayerLine]:
    """Display lines of the ways that are not in the routing graph (motorway/trunk, access-rejected): simplified to `display_meters`,
    then clipped to the province like the routing edges."""
    polygon_proj = proj.project_geom(control_polygon)
    prepared_polygon = prep(polygon_proj)
    lines: list[LayerLine] = []
    for group, way in layer_ways:
        projected = LineString([proj.project(lon, lat) for lon, lat in way.coords])
        simplified = projected.simplify(display_meters, preserve_topology=False)
        if simplified.is_empty:
            continue
        for part in clip_to_polygon(simplified, polygon_proj, prepared_polygon):
            if part.length < MIN_EDGE_LENGTH_M:
                continue
            cleaned: list[tuple[float, float]] = []
            for x, y in part.coords:
                c = proj.unproject(x, y)
                if not cleaned or coord_key(cleaned[-1]) != coord_key(c):
                    cleaned.append(c)
            if len(cleaned) >= 2:
                lines.append(LayerLine(group, way.highway_class, cleaned))
    return lines


# ---------------------------------------------------------------------------
# Optional lossy node contraction
# ---------------------------------------------------------------------------


def contract_short_edges(
    graph: Graph,
    threshold_m: float,
    measurements: dict[str, Any],
) -> Graph:
    """Contract edges shorter than ``threshold_m`` without deleting topology.

    Nodes joined by short edges are merged; long edges keep their shape but
    their endpoints move to the representative node coordinate (by less than
    the threshold). Self-loops are dropped and parallel edges are deduplicated
    by endpoints/attributes. Connected components are recomputed afterwards.
    """
    if threshold_m <= 0:
        return graph
    n = len(graph.nodes)
    parent = list(range(n))
    size = [1] * n

    def find(x: int) -> int:
        root = x
        while parent[root] != root:
            root = parent[root]
        while parent[x] != root:
            parent[x], x = root, parent[x]
        return root

    def union(a: int, b: int) -> None:
        ra, rb = find(a), find(b)
        if ra == rb:
            return
        if size[ra] < size[rb]:
            ra, rb = rb, ra
        parent[rb] = ra
        size[ra] += size[rb]

    short_edges = [edge for edge in graph.edges if edge.length_m < threshold_m and edge.a != edge.b]
    for edge in short_edges:
        union(edge.a, edge.b)

    roots = [find(i) for i in range(n)]
    root_to_new: dict[int, int] = {}
    new_nodes: list[tuple[float, float]] = []
    for node_id in range(n):
        root = roots[node_id]
        if root not in root_to_new:
            root_to_new[root] = len(new_nodes)
            new_nodes.append(graph.nodes[root])

    remapped: list[Edge] = []
    for edge in graph.edges:
        a = root_to_new[roots[edge.a]]
        b = root_to_new[roots[edge.b]]
        if a == b:
            continue
        geometry = (
            [(new_nodes[a][0], new_nodes[a][1])]
            + edge.geometry[1:-1]
            + [(new_nodes[b][0], new_nodes[b][1])]
        )
        remapped.append(
            Edge(
                a=a,
                b=b,
                length_m=edge.length_m,
                flags=edge.flags,
                highway_class=edge.highway_class,
                surface=edge.surface,
                geometry=geometry,
            )
        )

    # Collapse parallel edges that became identical after contraction.
    deduped: dict[tuple[int, int, int, int, int], Edge] = {}
    for edge in remapped:
        key = (min(edge.a, edge.b), max(edge.a, edge.b), edge.flags, edge.highway_class, edge.surface)
        existing = deduped.get(key)
        if existing is None or edge.length_m > existing.length_m:
            deduped[key] = edge
    new_edges = list(deduped.values())

    measurements["contraction"] = {
        "thresholdMeters": threshold_m,
        "shortEdgesContracted": len(short_edges),
        "nodesBefore": n,
        "nodesAfter": len(new_nodes),
        "edgesBefore": len(graph.edges),
        "edgesAfter": len(new_edges),
        "edgesRemovedAsSelfLoop": len(graph.edges) - len(remapped),
        "parallelEdgesCollapsed": len(remapped) - len(new_edges),
    }
    return Graph(nodes=new_nodes, edges=new_edges, component_ids=[0] * len(new_nodes), layer=graph.layer)


# ---------------------------------------------------------------------------
# Connected components
# ---------------------------------------------------------------------------


def clean_components(
    graph: Graph,
    measurements: dict[str, float],
    min_length_m: float = MIN_COMPONENT_LENGTH_M,
    min_edges: int = MIN_COMPONENT_EDGES,
) -> tuple[Graph, dict[str, Any]]:
    started = time.perf_counter()
    n = len(graph.nodes)
    adjacency: list[list[int]] = [[] for _ in range(n)]
    for eid, edge in enumerate(graph.edges):
        adjacency[edge.a].append(eid)
        if edge.b != edge.a:
            adjacency[edge.b].append(eid)

    seen = [False] * n
    components: list[dict[str, Any]] = []
    for start in range(n):
        if seen[start]:
            continue
        stack = [start]
        seen[start] = True
        node_ids: list[int] = []
        edge_ids: set[int] = set()
        while stack:
            node = stack.pop()
            node_ids.append(node)
            for eid in adjacency[node]:
                edge_ids.add(eid)
                other = graph.edges[eid].a if graph.edges[eid].b == node else graph.edges[eid].b
                if not seen[other]:
                    seen[other] = True
                    stack.append(other)
        total_length = sum(graph.edges[eid].length_m for eid in edge_ids)
        components.append(
            {
                "nodes": node_ids,
                "edges": edge_ids,
                "node_count": len(node_ids),
                "edge_count": len(edge_ids),
                "length_m": total_length,
            }
        )

    if not components:
        measurements["component_cleanup_s"] = time.perf_counter() - started
        return graph, {"components_before": 0, "components_kept": 0, "components_dropped": 0}

    components.sort(key=lambda c: c["length_m"], reverse=True)
    largest = components[0]
    kept: list[dict[str, Any]] = []
    dropped: list[dict[str, Any]] = []
    for i, comp in enumerate(components):
        if i == 0 or (comp["length_m"] >= min_length_m and comp["edge_count"] >= min_edges):
            kept.append(comp)
        else:
            dropped.append(comp)

    # Assign component IDs by descending length: 0 is the largest.
    component_of_node: dict[int, int] = {}
    for component_id, comp in enumerate(kept):
        comp["id"] = component_id
        for node in comp["nodes"]:
            component_of_node[node] = component_id

    kept_nodes = set()
    kept_edges = set()
    for comp in kept:
        kept_nodes.update(comp["nodes"])
        kept_edges.update(comp["edges"])

    remap: dict[int, int] = {}
    new_nodes: list[tuple[float, float]] = []
    new_component_ids: list[int] = []
    for old in sorted(kept_nodes):
        remap[old] = len(new_nodes)
        new_nodes.append(graph.nodes[old])
        new_component_ids.append(component_of_node[old])
    new_edges: list[Edge] = []
    for eid in sorted(kept_edges):
        edge = graph.edges[eid]
        new_edges.append(
            Edge(
                a=remap[edge.a],
                b=remap[edge.b],
                length_m=edge.length_m,
                flags=edge.flags,
                highway_class=edge.highway_class,
                surface=edge.surface,
                geometry=edge.geometry,
                display=edge.display,
            )
        )
    # The edges of the dropped components are not routed on, but the map still draws them (display layer).
    layer = list(graph.layer)
    for comp in dropped:
        for eid in sorted(comp["edges"]):
            edge = graph.edges[eid]
            layer.append(LayerLine(LAYER_GROUP_DROPPED, edge.highway_class, edge.display if edge.display is not None else edge.geometry))

    measurements["component_cleanup_s"] = time.perf_counter() - started
    info = {
        "components_before": len(components),
        "components_kept": len(kept),
        "components_dropped": len(dropped),
        "component_count": len(kept),
        "largest_component_id": 0,
        "dropped_nodes": sum(c["node_count"] for c in dropped),
        "dropped_edges": sum(c["edge_count"] for c in dropped),
        "dropped_length_km": sum(c["length_m"] for c in dropped) / 1000.0,
        "largest_component_nodes": largest["node_count"],
        "largest_component_edges": largest["edge_count"],
        "largest_component_length_km": largest["length_m"] / 1000.0,
        "kept_component_sizes": [
            {
                "id": c["id"],
                "nodes": c["node_count"],
                "edges": c["edge_count"],
                "lengthKm": round(c["length_m"] / 1000.0, 3),
            }
            for c in kept
        ],
        "dropped_component_sizes": [
            {
                "nodes": c["node_count"],
                "edges": c["edge_count"],
                "length_km": round(c["length_m"] / 1000.0, 3),
            }
            for c in dropped
        ],
    }
    return Graph(nodes=new_nodes, edges=new_edges, component_ids=new_component_ids, layer=layer), info


# ---------------------------------------------------------------------------
# .ogpx writer
# ---------------------------------------------------------------------------


def float32_at_least(value: float) -> float:
    """Smallest float32 that is >= value (value must be finite and >= 0)."""
    rounded = struct.unpack("<f", struct.pack("<f", value))[0]
    if rounded < value:
        bits = struct.unpack("<I", struct.pack("<f", rounded))[0]
        rounded = struct.unpack("<f", struct.pack("<I", bits + 1))[0]
    return rounded


def encode_u24(value: int) -> bytes:
    if not (0 <= value <= U24_MAX):
        raise RuntimeError(f"value {value} does not fit uint24")
    return value.to_bytes(3, "little")


def _encode_ring(points: list[tuple[int, int]]) -> bytes:
    """One ring: u32 point count, absolute int32 (lat, lon) of the first point, then
    int16 delta pairs with the same escape record as the edge geometry."""
    out = bytearray(struct.pack("<Iii", len(points), points[0][0], points[0][1]))
    prev_lat, prev_lon = points[0]
    for lat, lon in points[1:]:
        d_lat, d_lon = lat - prev_lat, lon - prev_lon
        if -32767 <= d_lat <= 32767 and -32767 <= d_lon <= 32767:
            out += struct.pack("<hh", d_lat, d_lon)
        else:
            out += struct.pack("<hii", GEOMETRY_ESCAPE_MARKER, d_lat, d_lon)
        prev_lat, prev_lon = lat, lon
    return bytes(out)


def _encode_polygon_block(geom: Polygon | MultiPolygon) -> bytes:
    parts = polygon_parts(geom)
    if len(parts) > 0xFFFF:
        raise RuntimeError("boundary has too many parts")
    out = bytearray(struct.pack("<H", len(parts)))
    for part in parts:
        rings = [part.exterior, *part.interiors]
        if len(rings) > 0xFFFF:
            raise RuntimeError("boundary part has too many rings")
        out += struct.pack("<H", len(rings))
        for ring in rings:
            coords = list(ring.coords)
            if len(coords) > 1 and coords[0] == coords[-1]:
                coords = coords[:-1]                      # the closing point is implicit
            points = [(round(lat * COORD_SCALE), round(lon * COORD_SCALE)) for lon, lat in coords]
            if len(points) < 3:
                raise RuntimeError("boundary ring has fewer than three points")
            out += _encode_ring(points)
    return bytes(out)


def encode_boundary(control: Polygon | MultiPolygon, display: Polygon | MultiPolygon) -> bytes:
    """Boundary section: u32 control length, u32 display length, control block, display block."""
    control_block = _encode_polygon_block(control)
    display_block = _encode_polygon_block(display)
    return struct.pack("<II", len(control_block), len(display_block)) + control_block + display_block


def decode_boundary_block(data: bytes, pos: int, end: int) -> list[list[list[tuple[int, int]]]]:
    """Inverse of `_encode_polygon_block`: parts -> rings -> (lat, lon) in 1e-6 degrees."""
    (part_count,) = struct.unpack_from("<H", data, pos)
    pos += 2
    parts = []
    for _ in range(part_count):
        (ring_count,) = struct.unpack_from("<H", data, pos)
        pos += 2
        rings = []
        for _ in range(ring_count):
            count, lat, lon = struct.unpack_from("<Iii", data, pos)
            pos += 12
            points = [(lat, lon)]
            for _ in range(count - 1):
                (d_lat,) = struct.unpack_from("<h", data, pos)
                if d_lat == GEOMETRY_ESCAPE_MARKER:
                    _marker, d_lat, d_lon = struct.unpack_from("<hii", data, pos)
                    pos += GEOMETRY_ESCAPE_SIZE
                else:
                    (d_lon,) = struct.unpack_from("<h", data, pos + 2)
                    pos += GEOMETRY_DELTA_SIZE
                lat += d_lat
                lon += d_lon
                points.append((lat, lon))
            rings.append(points)
        parts.append(rings)
    if pos != end:
        raise ValueError("boundary block length mismatch")
    return parts


def zigzag_varint(value: int) -> bytes:
    """Zigzag-mapped LEB128: small magnitudes of either sign take one byte."""
    n = (value << 1) ^ (value >> 63)
    out = bytearray()
    while n >= 0x80:
        out.append((n & 0x7F) | 0x80)
        n >>= 7
    out.append(n)
    return bytes(out)


def unsigned_varint(value: int) -> bytes:
    out = bytearray()
    while value >= 0x80:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def grid_node(raw_1e6: int) -> int:
    """A node coordinate (1e-6 degrees) on the display grid: round half up, the rule the reader uses (arithmetic shift)."""
    return (raw_1e6 + MAP_GRID_STEP // 2) >> 2


def grid_vertex(degrees: float) -> int:
    """A display vertex (degrees) on the 4e-6 degree grid (units of `MAP_GRID_STEP` * 1e-6 degrees)."""
    return math.floor(degrees * MAP_GRID_SCALE + 0.5)


def encode_display_geometry(edges: list[Edge], lat_i: list[int], lon_i: list[int]) -> tuple[bytes, dict[str, int]]:
    """Display geometry section (flag 0x0040).

    ``u32 byte offset of edge 0, 64, 128 ... and of the end of the data`` (``ceil(edges / 64) + 1`` entries, relative to the start of
    the data), then for every edge in edge order: the number of interior vertices (one byte, or ``0xFF`` and a ``u16`` from 255 on)
    and the vertices as zigzag-varint (dLat, dLon) pairs on the 4e-6 degree grid, the first as the difference from the grid position of
    node A (the reader takes node A from the node table), each later one from the previous. Edges without a display line (none)
    are stored as the routing edge's own interior vertices."""
    data = bytearray()
    block_offsets: list[int] = []
    interior_total = 0
    for edge_id, edge in enumerate(edges):
        if edge_id % DISPLAY_INDEX_BLOCK == 0:
            block_offsets.append(len(data))
        line = edge.display if edge.display is not None else edge.geometry
        prev_lat, prev_lon = grid_node(lat_i[edge.a]), grid_node(lon_i[edge.a])
        end = (grid_node(lat_i[edge.b]), grid_node(lon_i[edge.b]))
        points: list[tuple[int, int]] = []
        for lon, lat in line[1:-1]:
            q = (grid_vertex(lat), grid_vertex(lon))
            if q != (points[-1] if points else (prev_lat, prev_lon)):
                points.append(q)
        while points and points[-1] == end:
            points.pop()
        if len(points) > 0xFFFF:
            raise RuntimeError(f"edge {edge_id} has too many display vertices")
        data += bytes([len(points)]) if len(points) < 0xFF else bytes([0xFF]) + struct.pack("<H", len(points))
        for lat, lon in points:
            data += zigzag_varint(lat - prev_lat) + zigzag_varint(lon - prev_lon)
            prev_lat, prev_lon = lat, lon
        interior_total += len(points)
    block_offsets.append(len(data))
    index = struct.pack(f"<{len(block_offsets)}I", *block_offsets)
    return index + bytes(data), {"interior_vertices": interior_total, "data_bytes": len(data), "index_bytes": len(index)}


def encode_display_layer(lines: list[LayerLine]) -> tuple[bytes, dict[str, int]]:
    """Display layer section (flag 0x0080): ``u32 count, i32 originLat, i32 originLon`` (grid units), then per polyline
    ``u8 info`` (bits 0-4 highway class, bits 5-6 group), ``varint vertexCount`` (at least 2), ``u24 lat, u24 lon`` offset of the
    first vertex from the origin (grid units), then (count - 1) zigzag-varint delta pairs."""
    encoded: list[tuple[int, int, list[tuple[int, int]]]] = []
    for line in sorted(lines, key=lambda l: l.group):   # stable: motorway, access, dropped, border; each in pipeline order
        points: list[tuple[int, int]] = []
        for lon, lat in line.coords:
            q = (grid_vertex(lat), grid_vertex(lon))
            if not points or points[-1] != q:
                points.append(q)
        if len(points) >= 2:
            encoded.append((line.group, line.highway_class, points))
    if not encoded:
        return b"", {"polylines": 0, "vertices": 0}
    origin_lat = min(p[0] for _g, _c, pts in encoded for p in pts)
    origin_lon = min(p[1] for _g, _c, pts in encoded for p in pts)
    data = bytearray(struct.pack("<Iii", len(encoded), origin_lat, origin_lon))
    vertices = 0
    for group, highway_class, points in encoded:
        if highway_class > 0x1F or group > 3:
            raise RuntimeError("layer line class or group does not fit its byte")
        data.append(highway_class | (group << 5))
        data += unsigned_varint(len(points))
        data += encode_u24(points[0][0] - origin_lat) + encode_u24(points[0][1] - origin_lon)
        for (prev_lat, prev_lon), (lat, lon) in zip(points, points[1:]):
            data += zigzag_varint(lat - prev_lat) + zigzag_varint(lon - prev_lon)
        vertices += len(points)
    return bytes(data), {"polylines": len(encoded), "vertices": vertices}


def write_ogpx(
    path: Path,
    graph: Graph,
    plate: int,
    data_version: str,
    grid_cell_degrees: float = GRID_CELL_DEGREES,
    control: Polygon | MultiPolygon | None = None,
    display: Polygon | MultiPolygon | None = None,
) -> dict[str, Any]:
    started = time.perf_counter()
    n = len(graph.nodes)
    e = len(graph.edges)
    if n == 0 or e == 0:
        raise RuntimeError("refusing to write an empty graph")
    if len(graph.component_ids) != n:
        raise RuntimeError("component id array does not match node count")

    lat_i = [round(lat * COORD_SCALE) for _lon, lat in graph.nodes]
    lon_i = [round(lon * COORD_SCALE) for lon, _lat in graph.nodes]

    # The bbox must cover every stored coordinate, including interior shape
    # points that may lie slightly outside the endpoint bbox.
    all_lat = list(lat_i)
    all_lon = list(lon_i)
    for edge in graph.edges:
        for lon, lat in edge.geometry:
            all_lat.append(round(lat * COORD_SCALE))
            all_lon.append(round(lon * COORD_SCALE))
    min_lat = min(all_lat)
    max_lat = max(all_lat)
    min_lon = min(all_lon)
    max_lon = max(all_lon)
    if max_lat - min_lat > U24_MAX:
        raise RuntimeError("province latitude span does not fit uint24 at 1e-6 degrees")
    if max_lon - min_lon > U24_MAX:
        raise RuntimeError("province longitude span does not fit uint24 at 1e-6 degrees")

    # Grid (at most `grid_cell_degrees` per cell; actual size span/cols and
    # span/rows so reader and writer always agree on every node's cell).
    span_lat_raw = max_lat - min_lat
    span_lon_raw = max_lon - min_lon
    span_lat = span_lat_raw / COORD_SCALE
    span_lon = span_lon_raw / COORD_SCALE
    cols = max(1, int(math.ceil(span_lon / grid_cell_degrees)))
    rows = max(1, int(math.ceil(span_lat / grid_cell_degrees)))
    if cols > 0xFFFF or rows > 0xFFFF:
        raise RuntimeError("grid dimensions do not fit uint16")

    def cell_of(lat_value: int, lon_value: int) -> int:
        col = min(cols - 1, max(0, ((lon_value - min_lon) * cols) // span_lon_raw))
        row = min(rows - 1, max(0, ((lat_value - min_lat) * rows) // span_lat_raw))
        return row * cols + col

    # Renumber nodes in (cell, original id) order. Every cell then
    # owns a contiguous node-ID range and the cellNodes array disappears.
    node_cell = [cell_of(lat_i[i], lon_i[i]) for i in range(n)]
    order = sorted(range(n), key=lambda i: (node_cell[i], i))
    new_id = [0] * n
    for new, old in enumerate(order):
        new_id[old] = new
    graph = Graph(
        nodes=[graph.nodes[old] for old in order],
        edges=[
            Edge(
                a=new_id[edge.a],
                b=new_id[edge.b],
                length_m=edge.length_m,
                flags=edge.flags,
                highway_class=edge.highway_class,
                surface=edge.surface,
                geometry=edge.geometry,
                display=edge.display,
            )
            for edge in graph.edges
        ],
        component_ids=[graph.component_ids[old] for old in order],
        layer=graph.layer,
    )
    lat_i = [lat_i[old] for old in order]
    lon_i = [lon_i[old] for old in order]
    node_cell = [node_cell[old] for old in order]

    lat_offset = [value - min_lat for value in lat_i]
    lon_offset = [value - min_lon for value in lon_i]

    # Adjacency lists, grouped by node.
    adj_lists: list[list[tuple[int, int]]] = [[] for _ in range(n)]
    for eid, edge in enumerate(graph.edges):
        adj_lists[edge.a].append((eid, edge.b))
        if edge.b != edge.a:
            adj_lists[edge.b].append((eid, edge.a))
    first_adj: list[int] = []
    adj_count: list[int] = []
    adjacency: list[tuple[int, int]] = []
    for lst in adj_lists:
        first_adj.append(len(adjacency))
        adj_count.append(len(lst))
        adjacency.extend(lst)

    # Variable-length geometry: interior vertices only. Flat (two-point) edges
    # carry no geometry; endpoints come from the node table.
    geometry_bytes = bytearray()
    edge_records: list[tuple[int, int, float, int, int, int, int, int]] = []
    escape_count = 0
    flat_edges = 0
    max_length_delta = 0.0
    for edge_index, edge in enumerate(graph.edges):
        geom = edge.geometry
        if len(geom) < 2:
            raise RuntimeError("edge geometry has fewer than two vertices")
        start_lat = round(geom[0][1] * COORD_SCALE)
        start_lon = round(geom[0][0] * COORD_SCALE)
        end_lat = round(geom[-1][1] * COORD_SCALE)
        end_lon = round(geom[-1][0] * COORD_SCALE)
        if (start_lat, start_lon) != (lat_i[edge.a], lon_i[edge.a]):
            raise RuntimeError(f"edge {edge_index} geometry start does not match node A")
        if (end_lat, end_lon) != (lat_i[edge.b], lon_i[edge.b]):
            raise RuntimeError(f"edge {edge_index} geometry end does not match node B")

        interior = [(round(lat * COORD_SCALE), round(lon * COORD_SCALE)) for lon, lat in geom[1:-1]]
        # lengthMeters is the haversine length of the *stored*
        # (1e-6 quantised) polyline, rounded up to float32. This guarantees
        # length >= great-circle chord of the stored endpoints, which keeps the
        # router's straight-line A* heuristic consistent.
        stored_points = [(lon_i[edge.a] / COORD_SCALE, lat_i[edge.a] / COORD_SCALE)]
        stored_points += [(q_lon / COORD_SCALE, q_lat / COORD_SCALE) for q_lat, q_lon in interior]
        stored_points.append((lon_i[edge.b] / COORD_SCALE, lat_i[edge.b] / COORD_SCALE))
        stored_length = float32_at_least(polyline_length_m(stored_points))
        max_length_delta = max(max_length_delta, abs(stored_length - edge.length_m))
        if not interior:
            flat_edges += 1
            offset = 0
            count = 0
        else:
            offset = len(geometry_bytes)
            first_lat, first_lon = interior[0]
            geometry_bytes += encode_u24(first_lat - min_lat)
            geometry_bytes += encode_u24(first_lon - min_lon)
            prev_lat, prev_lon = first_lat, first_lon
            for cur_lat, cur_lon in interior[1:]:
                d_lat = cur_lat - prev_lat
                d_lon = cur_lon - prev_lon
                if -32767 <= d_lat <= 32767 and -32767 <= d_lon <= 32767:
                    geometry_bytes += struct.pack("<hh", d_lat, d_lon)
                else:
                    geometry_bytes += struct.pack("<hii", GEOMETRY_ESCAPE_MARKER, d_lat, d_lon)
                    escape_count += 1
                prev_lat, prev_lon = cur_lat, cur_lon
            count = len(interior)
            if count > 0xFFFF:
                raise RuntimeError("edge has too many interior vertices for uint16 count")

        edge_records.append(
            (
                edge.a,
                edge.b,
                stored_length,
                edge.flags,
                offset,
                count,
                edge.highway_class,
                edge.surface,
            )
        )

    # Grid index: cols*rows+1 cell start offsets only. Nodes are already in
    # cell order, so cell c owns node IDs cell_offsets[c] ..< cell_offsets[c+1].
    cell_counts = [0] * (cols * rows)
    for cell in node_cell:
        cell_counts[cell] += 1
    cell_offsets: list[int] = [0]
    for count in cell_counts:
        cell_offsets.append(cell_offsets[-1] + count)
    if any(node_cell[i] > node_cell[i + 1] for i in range(n - 1)):
        raise RuntimeError("nodes are not in grid-cell order")

    nodes_offset = HEADER_SIZE
    edges_offset = nodes_offset + NODE_RECORD_SIZE * n
    adjacency_offset = edges_offset + EDGE_RECORD_SIZE * e
    geometry_offset = adjacency_offset + ADJACENCY_RECORD_SIZE * len(adjacency)
    index_offset = geometry_offset + len(geometry_bytes)
    boundary_offset = index_offset + 4 * len(cell_offsets)
    boundary_bytes = encode_boundary(control, display) if control is not None and display is not None else b""
    # Optional sections: display geometry of every edge, display layer. The routing sections above are independent of them.
    display_geometry_bytes = b""
    display_geometry_info: dict[str, int] = {}
    if any(edge.display is not None for edge in graph.edges):
        display_geometry_bytes, display_geometry_info = encode_display_geometry(graph.edges, lat_i, lon_i)
    display_layer_bytes, display_layer_info = encode_display_layer(graph.layer) if graph.layer else (b"", {})
    display_geometry_offset = boundary_offset + len(boundary_bytes)
    display_layer_offset = display_geometry_offset + len(display_geometry_bytes)

    data_version_int = int(data_version.replace("-", ""))
    header = struct.pack(
        "<4sHHHHIiiiiIIIIHHQQQQQIQIIQQ",
        OGPX_MAGIC,
        OGPX_FORMAT_VERSION,
        HEADER_SIZE,
        plate,
        HEADER_FLAGS_REQUIRED
        | (HEADER_FLAG_BOUNDARY if boundary_bytes else 0)
        | (HEADER_FLAG_DISPLAY_GEOMETRY if display_geometry_bytes else 0)
        | (HEADER_FLAG_DISPLAY_LAYER if display_layer_bytes else 0),
        data_version_int,
        min_lat,
        min_lon,
        max_lat,
        max_lon,
        n,
        e,
        len(adjacency),
        len(geometry_bytes),
        cols,
        rows,
        nodes_offset,
        edges_offset,
        adjacency_offset,
        geometry_offset,
        index_offset,
        len(boundary_bytes),
        boundary_offset if boundary_bytes else 0,
        len(display_geometry_bytes),
        len(display_layer_bytes),
        display_geometry_offset if display_geometry_bytes else 0,
        display_layer_offset if display_layer_bytes else 0,
    )
    assert len(header) == HEADER_SIZE, len(header)

    with path.open("wb") as fh:
        fh.write(header)
        for node_id in range(n):
            fh.write(encode_u24(lat_offset[node_id]))
            fh.write(encode_u24(lon_offset[node_id]))
            fh.write(
                struct.pack(
                    "<IIH",
                    first_adj[node_id],
                    adj_count[node_id],
                    graph.component_ids[node_id],
                )
            )
        for a, b, length, flags, offset, count, hclass, surface in edge_records:
            fh.write(struct.pack("<IIfIHBBB", a, b, length, offset, count, flags, hclass, surface))
        for eid, other in adjacency:
            fh.write(struct.pack("<II", eid, other))
        fh.write(geometry_bytes)
        fh.write(struct.pack(f"<{len(cell_offsets)}I", *cell_offsets))
        fh.write(boundary_bytes)
        fh.write(display_geometry_bytes)
        fh.write(display_layer_bytes)

    size = path.stat().st_size
    info = {
        "bytes": size,
        "node_count": n,
        "edge_count": e,
        "adjacency_count": len(adjacency),
        "geometry_bytes": len(geometry_bytes),
        "flat_edge_count": flat_edges,
        "geometry_escape_count": escape_count,
        "max_quantised_length_delta_m": max_length_delta,
        "component_count": (max(graph.component_ids) + 1) if graph.component_ids else 0,
        "grid_cols": cols,
        "grid_rows": rows,
        "boundary_bytes": len(boundary_bytes),
        "display_geometry_bytes": len(display_geometry_bytes),
        "display_geometry": display_geometry_info,
        "display_layer_bytes": len(display_layer_bytes),
        "display_layer": display_layer_info,
        "bbox": [min_lat / COORD_SCALE, min_lon / COORD_SCALE, max_lat / COORD_SCALE, max_lon / COORD_SCALE],
        "section_bytes": {
            "header": HEADER_SIZE,
            "nodes": NODE_RECORD_SIZE * n,
            "edges": EDGE_RECORD_SIZE * e,
            "adjacency": ADJACENCY_RECORD_SIZE * len(adjacency),
            "geometry": len(geometry_bytes),
            "grid_index": 4 * (cols * rows + 1),
            "boundary": len(boundary_bytes),
            "display_geometry": len(display_geometry_bytes),
            "display_layer": len(display_layer_bytes),
        },
        "write_s": time.perf_counter() - started,
    }
    return info


# ---------------------------------------------------------------------------
# Visual verification (SVG, no external dependencies)
# ---------------------------------------------------------------------------


def write_svg(
    path: Path,
    graph: Graph,
    boundary: Polygon | MultiPolygon,
    title: str,
    component_info: dict[str, Any] | None = None,
    max_dimension: int = 1600,
    use_geometry: bool = True,
    edge_stride: int = 1,
) -> dict[str, Any]:
    import colorsys
    import html

    min_lon, min_lat, max_lon, max_lat = boundary.bounds
    mid_lat = (min_lat + max_lat) / 2.0
    kx = math.cos(math.radians(mid_lat))
    span_x = (max_lon - min_lon) * kx
    span_y = max_lat - min_lat
    if span_x <= 0 or span_y <= 0:
        raise ValueError("empty boundary bounds")
    scale = max_dimension / max(span_x, span_y)
    padding = 24.0
    width = span_x * scale + padding * 2
    height = span_y * scale + padding * 2

    def xy(lon: float, lat: float) -> tuple[float, float]:
        return (padding + (lon - min_lon) * kx * scale, padding + (max_lat - lat) * scale)

    def polygon_path(poly: Polygon) -> str:
        chunks: list[str] = []
        for ring in [poly.exterior, *poly.interiors]:
            coords = list(ring.coords)
            if not coords:
                continue
            x, y = xy(coords[0][0], coords[0][1])
            chunks.append(f"M {x:.1f} {y:.1f}")
            for lon, lat in coords[1:]:
                x, y = xy(lon, lat)
                chunks.append(f"L {x:.1f} {y:.1f}")
            chunks.append("Z")
        return " ".join(chunks)

    by_component: dict[int, list[int]] = defaultdict(list)
    for eid, edge in enumerate(graph.edges):
        if edge_stride > 1 and eid % edge_stride != 0:
            continue
        comp = graph.component_ids[edge.a] if edge.a < len(graph.component_ids) else 0
        by_component[comp].append(eid)

    palette: list[str] = []
    for i in range(max(1, len(by_component))):
        hue = (i * 0.618033988749895) % 1.0
        r, g, b = colorsys.hsv_to_rgb(hue, 0.62, 0.82)
        palette.append(f"#{int(r * 255):02x}{int(g * 255):02x}{int(b * 255):02x}")
    if palette:
        palette[0] = "#4a4f55"  # largest component: neutral dark grey

    parts: list[str] = []
    parts.append(
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width:.0f}" height="{height:.0f}" '
        f'viewBox="0 0 {width:.0f} {height:.0f}">'
    )
    parts.append(f'<rect x="0" y="0" width="{width:.0f}" height="{height:.0f}" fill="#ffffff"/>')
    parts.append(
        f'<text x="{padding:.0f}" y="18" font-family="Helvetica,Arial,sans-serif" '
        f'font-size="14" font-weight="bold" fill="#111111">{html.escape(title)}</text>'
    )

    for comp in sorted(by_component):
        color = palette[comp % len(palette)]
        segments: list[str] = []
        for eid in by_component[comp]:
            edge = graph.edges[eid]
            if use_geometry:
                points = edge.geometry
            else:
                points = [edge.geometry[0], edge.geometry[-1]]
            for (lon0, lat0), (lon1, lat1) in zip(points, points[1:]):
                x0, y0 = xy(lon0, lat0)
                x1, y1 = xy(lon1, lat1)
                segments.append(f"M {x0:.1f} {y0:.1f} L {x1:.1f} {y1:.1f}")
        parts.append(
            f'<path d="{" ".join(segments)}" fill="none" stroke="{color}" '
            f'stroke-width="0.55" stroke-linecap="round" opacity="0.85"/>'
        )

    boundary_paths = " ".join(polygon_path(poly) for poly in polygon_parts(boundary))
    parts.append(
        f'<path d="{boundary_paths}" fill="none" stroke="#111111" stroke-width="1.7"/>'
    )

    # Legend (top-left, under the title).
    legend_y = 40.0
    for comp in sorted(by_component):
        color = palette[comp % len(palette)]
        label = f"component {comp}"
        if component_info:
            for entry in component_info.get("kept_component_sizes", []):
                if entry.get("id") == comp:
                    label = (
                        f"component {comp}: {entry['nodes']:,} nodes, "
                        f"{entry['edges']:,} edges, {entry['lengthKm']:,.1f} km"
                    )
                    break
        parts.append(
            f'<rect x="{padding:.0f}" y="{legend_y - 8:.0f}" width="10" height="10" fill="{color}"/>'
        )
        parts.append(
            f'<text x="{padding + 16:.0f}" y="{legend_y:.0f}" font-family="Helvetica,Arial,sans-serif" '
            f'font-size="11" fill="#222222">{html.escape(label)}</text>'
        )
        legend_y += 16.0

    parts.append("</svg>")
    path.write_text("\n".join(parts) + "\n", encoding="utf-8")
    return {
        "bytes": path.stat().st_size,
        "width": round(width),
        "height": round(height),
        "components": len(by_component),
        "use_geometry": use_geometry,
    }


# ---------------------------------------------------------------------------
# .ogpx reader (used by the Python tests and round-trip validation)
# ---------------------------------------------------------------------------


class OGPXReader:
    def __init__(self, path: Path):
        self.path = Path(path)
        self.data = self.path.read_bytes()
        if len(self.data) < HEADER_SIZE:
            raise ValueError("file too small")
        (
            magic,
            self.format_version,
            self.header_size,
            self.province_code,
            self.flags,
            self.data_version,
            self.min_lat,
            self.min_lon,
            self.max_lat,
            self.max_lon,
            self.node_count,
            self.edge_count,
            self.adjacency_count,
            self.geometry_bytes,
            self.grid_cols,
            self.grid_rows,
            self.nodes_offset,
            self.edges_offset,
            self.adjacency_offset,
            self.geometry_offset,
            self.index_offset,
            self.boundary_bytes,
            self.boundary_offset,
            self.display_geometry_bytes,
            self.display_layer_bytes,
            self.display_geometry_offset,
            self.display_layer_offset,
        ) = struct.unpack_from("<4sHHHHIiiiiIIIIHHQQQQQIQIIQQ", self.data, 0)
        if magic != OGPX_MAGIC:
            raise ValueError("bad magic")
        if self.format_version != OGPX_FORMAT_VERSION:
            raise ValueError("unsupported format version")
        if self.flags & HEADER_FLAGS_REQUIRED != HEADER_FLAGS_REQUIRED:
            raise ValueError("missing required header flags")
        if self.header_size != HEADER_SIZE:
            raise ValueError("unexpected header size")
        if self.nodes_offset != HEADER_SIZE:
            raise ValueError("unexpected nodes offset")
        if (
            self.edges_offset < self.nodes_offset + NODE_RECORD_SIZE * self.node_count
            or self.adjacency_offset < self.edges_offset + EDGE_RECORD_SIZE * self.edge_count
            or self.geometry_offset < self.adjacency_offset + ADJACENCY_RECORD_SIZE * self.adjacency_count
            or self.index_offset < self.geometry_offset + self.geometry_bytes
        ):
            raise ValueError("invalid section offsets")
        self._cell_offsets = list(
            struct.unpack_from(f"<{self.grid_cols * self.grid_rows + 1}I", self.data, self.index_offset)
        )
        if self._cell_offsets[0] != 0 or self._cell_offsets[-1] != self.node_count:
            raise ValueError("grid index does not cover every node")
        if any(a > b for a, b in zip(self._cell_offsets, self._cell_offsets[1:])):
            raise ValueError("grid cell offsets are not monotonic")
        index_end = self.index_offset + 4 * (self.grid_cols * self.grid_rows + 1)
        self.has_boundary = bool(self.flags & HEADER_FLAG_BOUNDARY)
        self.has_display_geometry = bool(self.flags & HEADER_FLAG_DISPLAY_GEOMETRY)
        self.has_display_layer = bool(self.flags & HEADER_FLAG_DISPLAY_LAYER)
        if self.has_boundary:
            if self.boundary_offset != index_end or self.boundary_bytes <= 8:
                raise ValueError("invalid boundary section")
        elif self.boundary_bytes != 0 or self.boundary_offset != 0:
            raise ValueError("boundary fields set without the boundary flag")
        # Sections follow one another without gaps: grid index, boundary, display geometry, display layer; the file ends with the last.
        position = index_end + self.boundary_bytes
        if self.has_display_geometry:
            if self.display_geometry_offset != position or self.display_geometry_bytes <= 0:
                raise ValueError("invalid display geometry section")
            position += self.display_geometry_bytes
        elif self.display_geometry_bytes != 0 or self.display_geometry_offset != 0:
            raise ValueError("display geometry fields set without the flag")
        if self.has_display_layer:
            if self.display_layer_offset != position or self.display_layer_bytes <= 12:
                raise ValueError("invalid display layer section")
            position += self.display_layer_bytes
        elif self.display_layer_bytes != 0 or self.display_layer_offset != 0:
            raise ValueError("display layer fields set without the flag")
        if len(self.data) != position:
            raise ValueError("unexpected file size")

    def read_boundary(self) -> tuple[list, list] | None:
        """(control, display) as parts -> rings -> (lat, lon) in 1e-6 degrees, or None."""
        if not self.has_boundary:
            return None
        control_len, display_len = struct.unpack_from("<II", self.data, self.boundary_offset)
        start = self.boundary_offset + 8
        if 8 + control_len + display_len != self.boundary_bytes:
            raise ValueError("boundary block lengths do not add up")
        control = decode_boundary_block(self.data, start, start + control_len)
        display = decode_boundary_block(self.data, start + control_len, start + control_len + display_len)
        return control, display

    def cell_nodes(self, cell: int) -> range:
        """Node IDs of a cell are a contiguous range."""
        return range(self._cell_offsets[cell], self._cell_offsets[cell + 1])

    def node(self, node_id: int) -> tuple[float, float, int, int, int]:
        offset = self.nodes_offset + NODE_RECORD_SIZE * node_id
        lat_offset = int.from_bytes(self.data[offset : offset + 3], "little")
        lon_offset = int.from_bytes(self.data[offset + 3 : offset + 6], "little")
        first_adj, adj_count = struct.unpack_from("<II", self.data, offset + 6)
        component_id = struct.unpack_from("<H", self.data, offset + 14)[0]
        return (
            (lat_offset + self.min_lat) / COORD_SCALE,
            (lon_offset + self.min_lon) / COORD_SCALE,
            first_adj,
            adj_count,
            component_id,
        )

    def edge(self, edge_id: int) -> tuple[int, int, float, int, int, int, int, int]:
        a, b, length, offset, count, flags, hclass, surface = struct.unpack_from(
            "<IIfIHBBB", self.data, self.edges_offset + EDGE_RECORD_SIZE * edge_id
        )
        return (a, b, length, flags, offset, count, hclass, surface)

    def edge_geometry(self, edge_id: int) -> list[tuple[float, float]]:
        a, b, _length, _flags, offset, count, _hclass, _surface = self.edge(edge_id)
        a_lat, a_lon, _fa, _ac, _ca = self.node(a)
        b_lat, b_lon, _fb, _bc, _cb = self.node(b)
        if count == 0:
            return [(a_lat, a_lon), (b_lat, b_lon)]
        pos = self.geometry_offset + offset
        first_lat = int.from_bytes(self.data[pos : pos + 3], "little") + self.min_lat
        first_lon = int.from_bytes(self.data[pos + 3 : pos + 6], "little") + self.min_lon
        pos += GEOMETRY_FIRST_SIZE
        points: list[tuple[float, float]] = [(a_lat, a_lon), (first_lat / COORD_SCALE, first_lon / COORD_SCALE)]
        prev_lat, prev_lon = first_lat, first_lon
        for _ in range(1, count):
            d_lat = struct.unpack_from("<h", self.data, pos)[0]
            if d_lat == GEOMETRY_ESCAPE_MARKER:
                _marker, d_lat, d_lon = struct.unpack_from("<hii", self.data, pos)
                pos += GEOMETRY_ESCAPE_SIZE
            else:
                d_lon = struct.unpack_from("<h", self.data, pos + 2)[0]
                pos += GEOMETRY_DELTA_SIZE
            prev_lat += d_lat
            prev_lon += d_lon
            points.append((prev_lat / COORD_SCALE, prev_lon / COORD_SCALE))
        points.append((b_lat, b_lon))
        return points

    def _display_offsets(self) -> list[int]:
        """Absolute byte offset of every edge's display record (a sequential scan that skips each record)."""
        if getattr(self, "_display_offset_cache", None) is not None:
            return self._display_offset_cache
        blocks = (self.edge_count + DISPLAY_INDEX_BLOCK - 1) // DISPLAY_INDEX_BLOCK
        index_size = 4 * (blocks + 1)
        start = self.display_geometry_offset
        block_offsets = struct.unpack_from(f"<{blocks + 1}I", self.data, start)
        data_start = start + index_size
        offsets: list[int] = []
        pos = data_start
        for edge_id in range(self.edge_count):
            if edge_id % DISPLAY_INDEX_BLOCK == 0 and data_start + block_offsets[edge_id // DISPLAY_INDEX_BLOCK] != pos:
                raise ValueError(f"display geometry index is wrong at edge {edge_id}")
            offsets.append(pos)
            count = self.data[pos]
            pos += 1
            if count == 0xFF:
                count = struct.unpack_from("<H", self.data, pos)[0]
                pos += 2
            for _ in range(2 * count):
                while self.data[pos] & 0x80:
                    pos += 1
                pos += 1
        if pos != data_start + block_offsets[-1] or pos != start + self.display_geometry_bytes:
            raise ValueError("display geometry section length does not match its records")
        self._display_offset_cache = offsets
        return offsets

    def _varint(self, pos: int) -> tuple[int, int]:
        result = shift = 0
        while True:
            byte = self.data[pos]
            pos += 1
            result |= (byte & 0x7F) << shift
            if not byte & 0x80:
                return result, pos
            shift += 7

    def display_geometry(self, edge_id: int) -> list[tuple[float, float]]:
        """The display line of an edge as (lat, lon) in degrees: node A, the stored vertices on the 4e-6 grid, node B. A pack
        without the section returns the routing geometry."""
        if not self.has_display_geometry:
            return self.edge_geometry(edge_id)
        a, b, *_rest = self.edge(edge_id)
        a_lat, a_lon, *_ = self.node(a)
        b_lat, b_lon, *_ = self.node(b)
        pos = self._display_offsets()[edge_id]
        count = self.data[pos]
        pos += 1
        if count == 0xFF:
            count = struct.unpack_from("<H", self.data, pos)[0]
            pos += 2
        lat = grid_node(round(a_lat * COORD_SCALE))
        lon = grid_node(round(a_lon * COORD_SCALE))
        points = [(a_lat, a_lon)]
        for _ in range(count):
            raw, pos = self._varint(pos)
            d_lat = (raw >> 1) ^ -(raw & 1)
            raw, pos = self._varint(pos)
            d_lon = (raw >> 1) ^ -(raw & 1)
            lat += d_lat
            lon += d_lon
            points.append((lat / MAP_GRID_SCALE, lon / MAP_GRID_SCALE))
        points.append((b_lat, b_lon))
        return points

    def read_display_layer(self) -> list[tuple[int, int, list[tuple[float, float]]]]:
        """(group, highway class, [(lat, lon) in degrees]) of every layer polyline."""
        if not self.has_display_layer:
            return []
        start = self.display_layer_offset
        count, origin_lat, origin_lon = struct.unpack_from("<Iii", self.data, start)
        pos = start + 12
        lines = []
        for _ in range(count):
            info = self.data[pos]
            pos += 1
            n, pos = self._varint(pos)
            lat = int.from_bytes(self.data[pos : pos + 3], "little") + origin_lat
            lon = int.from_bytes(self.data[pos + 3 : pos + 6], "little") + origin_lon
            pos += 6
            points = [(lat / MAP_GRID_SCALE, lon / MAP_GRID_SCALE)]
            for _ in range(n - 1):
                raw, pos = self._varint(pos)
                lat += (raw >> 1) ^ -(raw & 1)
                raw, pos = self._varint(pos)
                lon += (raw >> 1) ^ -(raw & 1)
                points.append((lat / MAP_GRID_SCALE, lon / MAP_GRID_SCALE))
            lines.append((info >> 5, info & 0x1F, points))
        if pos != start + self.display_layer_bytes:
            raise ValueError("display layer section length does not match its records")
        return lines

    def nearest_node(
        self,
        lat: float,
        lon: float,
        component_id: int | None = None,
        max_distance_m: float = math.inf,
    ) -> tuple[int, float] | None:
        if not (math.isfinite(lat) and math.isfinite(lon)):
            return None
        if max_distance_m < 0 or math.isnan(max_distance_m):
            return None
        cell_lat = (self.max_lat - self.min_lat) / COORD_SCALE / self.grid_rows
        cell_lon = (self.max_lon - self.min_lon) / COORD_SCALE / self.grid_cols
        if cell_lat <= 0 or cell_lon <= 0:
            return None
        # Integer cell lookup, identical to the writer's placement formula.
        lon_raw = round(lon * COORD_SCALE)
        lat_raw = round(lat * COORD_SCALE)
        span_lon_raw = self.max_lon - self.min_lon
        span_lat_raw = self.max_lat - self.min_lat
        col = ((lon_raw - self.min_lon) * self.grid_cols) // span_lon_raw
        row = ((lat_raw - self.min_lat) * self.grid_rows) // span_lat_raw
        col = min(self.grid_cols - 1, max(0, col))
        row = min(self.grid_rows - 1, max(0, row))
        best: tuple[int, float] | None = None
        # Conservative lower bound on metres per degree: 111_000 is below the
        # meridional length, and cos(max latitude) is the smallest longitude
        # scale anywhere in the bbox (or at the query point when it is farther
        # north). This keeps the early-exit rule sound.
        max_abs_lat = max(abs(self.max_lat / COORD_SCALE), abs(self.min_lat / COORD_SCALE), abs(lat))
        min_cell = min(cell_lat, cell_lon * math.cos(math.radians(max_abs_lat))) * 111_000.0
        grid_max_ring = max(self.grid_cols, self.grid_rows)
        if math.isfinite(max_distance_m) and min_cell > 0:
            max_ring = min(grid_max_ring, int(math.ceil(max_distance_m / min_cell)))
        else:
            max_ring = grid_max_ring

        for ring in range(max_ring + 1):
            if ring == 0:
                rows = [row]
                cols = [col]
                cells_to_visit = [(row, col)]
            else:
                cells_to_visit = []
                top = row - ring
                bottom = row + ring
                left = col - ring
                right = col + ring
                if top >= 0:
                    for c in range(max(0, left), min(self.grid_cols - 1, right) + 1):
                        cells_to_visit.append((top, c))
                if bottom < self.grid_rows:
                    for c in range(max(0, left), min(self.grid_cols - 1, right) + 1):
                        cells_to_visit.append((bottom, c))
                if left >= 0:
                    for r in range(max(0, top + 1), min(self.grid_rows - 1, bottom - 1) + 1):
                        cells_to_visit.append((r, left))
                if right < self.grid_cols:
                    for r in range(max(0, top + 1), min(self.grid_rows - 1, bottom - 1) + 1):
                        cells_to_visit.append((r, right))

            for r, c in cells_to_visit:
                cell = r * self.grid_cols + c
                for node_id in self.cell_nodes(cell):
                    nlat, nlon, _fa, _ac, node_component = self.node(node_id)
                    if component_id is not None and node_component != component_id:
                        continue
                    d = haversine_m((lon, lat), (nlon, nlat))
                    if d <= max_distance_m and (best is None or d < best[1]):
                        best = (node_id, d)

            if best is not None:
                if ring == 0 and best[1] == 0:
                    break
                if ring >= 1 and best[1] <= ring * min_cell:
                    break
            elif math.isfinite(max_distance_m) and ring * min_cell > max_distance_m:
                break
        return best


# ---------------------------------------------------------------------------
# Manifest / data version / report
# ---------------------------------------------------------------------------


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def update_manifest(out_dir: Path, record: dict[str, Any], data_version: str) -> dict[str, Any]:
    manifest_path = out_dir / "provinces.json"
    if manifest_path.exists():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    else:
        manifest = {
            "dataVersion": data_version,
            "formatVersion": OGPX_FORMAT_VERSION,
            "provinces": [],
        }
    manifest["dataVersion"] = data_version
    manifest["formatVersion"] = OGPX_FORMAT_VERSION
    records = [r for r in manifest.get("provinces", []) if r.get("code") != record["code"]]
    records.append(record)
    records.sort(key=lambda r: int(r.get("plate", 0)))
    manifest["provinces"] = records
    manifest_path.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return manifest


def update_data_version(
    out_dir: Path,
    data_version: str,
    osm_snapshot: str,
    source_name: str,
    province_code: str,
) -> dict[str, Any]:
    path = out_dir / "data-version.json"
    if path.exists():
        payload = json.loads(path.read_text(encoding="utf-8"))
    else:
        payload = {"provinces": []}
    payload.update(
        {
            "dataVersion": data_version,
            "osmSnapshot": osm_snapshot,
            "source": source_name,
            "formatVersion": OGPX_FORMAT_VERSION,
            "buildScriptVersion": SCRIPT_VERSION,
            "generatedAt": now_iso(),
        }
    )
    provinces = set(payload.get("provinces", []))
    provinces.add(province_code)
    payload["provinces"] = sorted(provinces)
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return payload


def read_osm_snapshot(pbf: Path) -> str:
    # Geofabrik file names carry the snapshot date: turkey-261108.osm.pbf.
    stem = pbf.name
    for token in stem.replace(".", "-").split("-"):
        if len(token) == 6 and token.isdigit():
            yy, mm, dd = token[:2], token[2:4], token[4:6]
            return f"20{yy}-{mm}-{dd}"
    return "unknown"


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def build(args: argparse.Namespace) -> dict[str, Any]:
    pbf = Path(args.pbf).expanduser().resolve()
    out_dir = Path(args.out).expanduser().resolve()
    work = Path(args.work).expanduser().resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    work.mkdir(parents=True, exist_ok=True)

    plate = int(args.province)
    if plate not in PROVINCES:
        raise SystemExit(f"unknown province plate: {plate}")
    name_tr, name_en = PROVINCES[plate]
    province_code = f"TR-{plate:02d}"
    slug = f"tr-{plate:02d}"
    data_version = args.data_version or datetime.now().strftime("%Y-%m-%d")
    osm_snapshot = read_osm_snapshot(pbf)

    if not pbf.exists():
        raise SystemExit(f"PBF not found: {pbf}")

    measurements: dict[str, Any] = {
        "province": name_tr,
        "provinceCode": province_code,
        "dataVersion": data_version,
        "osmSnapshot": osm_snapshot,
        "source": pbf.name,
        "simplifyMeters": args.simplify_meters,
        "displayMeters": args.display_meters,
        "gridCellDegrees": args.grid_cell_degrees,
        "dropServiceSubtypes": bool(args.drop_service_subtypes),
        "contractShortEdgesMeters": args.contract_short_edges_meters,
    }
    total_started = time.perf_counter()

    print(f"[1/8] Boundary relations: {name_tr} ({province_code})", flush=True)
    admin_geojson = work / "admin4.geojson"
    if not (args.reuse and admin_geojson.exists()):
        extract_admin4_geojson(pbf, work, measurements)
    raw_geom, props = load_province_boundary(admin_geojson, plate)
    measurements["boundary_osm_name"] = props.get("name", "")
    measurements["boundary_osm_id"] = get_prop(props, "id")
    measurements["boundary_iso"] = props.get("ISO3166-2", "")

    print("[2/8] Validating and simplifying boundary", flush=True)
    control, display, boundary_info = validate_and_simplify_boundary(raw_geom, work, plate, measurements, slug)
    measurements["boundary"] = boundary_info

    province_pbf = work / f"{slug}.osm.pbf"
    print("[3/8] osmium extract --strategy=complete_ways", flush=True)
    if not (args.reuse and province_pbf.exists()):
        measurements["osmium_extract_s"] = run(
            [
                "osmium",
                "extract",
                "--polygon",
                str(work / f"{slug}-control.geojson"),
                "--strategy=complete_ways",
                str(pbf),
                "-o",
                str(province_pbf),
                "-O",
                "--progress",
            ]
        )
    measurements["province_pbf_bytes"] = province_pbf.stat().st_size

    print("[4/8] Filtering highways and exporting GeoJSON", flush=True)
    highways_pbf = work / f"{slug}-highways.osm.pbf"
    highways_geojson = work / f"{slug}-highways.geojson"
    if not (args.reuse and highways_geojson.exists()):
        measurements["highway_filter_s"] = run(
            ["osmium", "tags-filter", str(province_pbf), "w/highway", "-o", str(highways_pbf), "-O", "--progress"]
        )
        measurements["highway_export_s"] = run(
            [
                "osmium",
                "export",
                str(highways_pbf),
                "--geometry-types=linestring",
                "-f",
                "geojson",
                "-a",
                "type,id,way_nodes",
                "-o",
                str(highways_geojson),
                "-O",
            ]
        )
    measurements["highway_geojson_bytes"] = highways_geojson.stat().st_size

    print("[5/8] Building and splitting the graph", flush=True)
    started = time.perf_counter()
    layer_ways: list[tuple[int, Way]] = []
    ways, way_stats = parse_highway_geojson(
        highways_geojson,
        drop_service_subtypes=args.drop_service_subtypes,
        layer_ways=layer_ways if args.display_meters > 0 else None,
    )
    measurements["parse_ways_s"] = time.perf_counter() - started
    measurements["way_stats"] = way_stats
    started = time.perf_counter()
    segments = split_ways_at_intersections(ways)
    measurements["split_s"] = time.perf_counter() - started
    measurements["segment_count"] = len(segments)

    print("[6/8] Simplify first, then clip to the province polygon", flush=True)
    min_lon, min_lat, max_lon, max_lat = control.bounds
    proj = LocalProjection.from_bounds(min_lon, min_lat, max_lon, max_lat)
    graph = simplify_and_clip(segments, control, proj, measurements, simplify_meters=args.simplify_meters,
                              display_meters=args.display_meters)
    if args.contract_short_edges_meters and args.contract_short_edges_meters > 0:
        graph = contract_short_edges(graph, args.contract_short_edges_meters, measurements)
    measurements["graph_before_cleanup"] = {"nodes": len(graph.nodes), "edges": len(graph.edges)}

    print("[7/8] Connected-component cleanup", flush=True)
    graph, component_info = clean_components(graph, measurements, min_length_m=args.min_component_km * 1000.0)
    measurements["components"] = component_info
    if args.display_meters > 0:
        # Display layer: motorway/trunk and access-rejected ways (the dropped components and the border remnants are in the layer already).
        graph.layer.extend(layer_lines_from_ways(layer_ways, control, proj, display_meters=args.display_meters))
        measurements["display_layer_lines"] = {
            name: sum(1 for line in graph.layer if line.group == group)
            for name, group in (("motorway", LAYER_GROUP_MOTORWAY), ("access", LAYER_GROUP_ACCESS),
                                ("dropped", LAYER_GROUP_DROPPED), ("border", LAYER_GROUP_BORDER))
        }
    measurements["graph_after_cleanup"] = {"nodes": len(graph.nodes), "edges": len(graph.edges)}
    measurements["total_length_km"] = sum(e.length_m for e in graph.edges) / 1000.0

    print("[8/8] Writing .ogpx + manifest", flush=True)
    filename = f"tr-{plate:02d}-{name_en.lower()}.ogpx"
    ogpx_path = out_dir / filename
    write_info = write_ogpx(ogpx_path, graph, plate, data_version, grid_cell_degrees=args.grid_cell_degrees,
                            control=control, display=display)
    measurements["ogpx"] = write_info
    measurements["ogpx_sha256"] = sha256_file(ogpx_path)

    # Visual verification output (dependency-free SVG). Full edge geometry is
    # used for small graphs; very large graphs fall back to endpoint lines so
    # the SVG stays manageable.
    root = Path(__file__).resolve().parent.parent
    if args.no_svg:
        measurements["svg"] = None
    else:
        svg_path = (
            Path(args.svg).expanduser().resolve()
            if args.svg
            else root / "Tools/data/reports" / f"{slug}-graph.svg"
        )
        svg_path.parent.mkdir(parents=True, exist_ok=True)
        svg_info = write_svg(
            svg_path,
            graph,
            control,
            f"{name_tr} ({province_code}) - {len(graph.nodes):,} nodes / {len(graph.edges):,} edges",
            component_info,
            use_geometry=len(graph.edges) <= 250_000,
        )
        measurements["svg"] = {"path": str(svg_path), **svg_info}

    record = {
        "code": province_code,
        "plate": plate,
        "nameTr": name_tr,
        "nameEn": name_en,
        "file": filename,
        "bytes": ogpx_path.stat().st_size,
        "sha256": measurements["ogpx_sha256"],
        "bbox": [write_info["bbox"][1], write_info["bbox"][0], write_info["bbox"][3], write_info["bbox"][2]],
        "dataVersion": data_version,
        "nodeCount": write_info["node_count"],
        "edgeCount": write_info["edge_count"],
        "componentCount": write_info["component_count"],
        "largestComponentId": 0,
        "components": component_info["kept_component_sizes"],
    }
    update_manifest(out_dir, record, data_version)
    update_data_version(out_dir, data_version, osm_snapshot, pbf.name, province_code)

    measurements["total_s"] = time.perf_counter() - total_started
    measurements["finishedAt"] = now_iso()

    report_path = Path(args.report).expanduser().resolve() if args.report else (
        Path(__file__).resolve().parent.parent / "Tools/data/reports" / f"{slug}-build.json"
    )
    if report_path:
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(json.dumps(measurements, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    return measurements


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="Build a province .ogpx routing graph from OSM.")
    parser.add_argument("--pbf", default=str(root / "Tools/data/turkey-261108.osm.pbf"))
    parser.add_argument("--province", default="39", help="province plate code (default: 39 Kırklareli)")
    parser.add_argument("--out", default=str(root / "OppenGPX/Resources/Routing"))
    parser.add_argument("--work", default=str(root / "Tools/data/work"))
    parser.add_argument("--report", default=None, help="report path (default: Tools/data/reports/<slug>-build.json)")
    parser.add_argument("--svg", default=None, help="visual verification SVG path (default: Tools/data/reports/<slug>-graph.svg)")
    parser.add_argument("--data-version", default=None)
    parser.add_argument("--min-component-km", type=float, default=MIN_COMPONENT_LENGTH_M / 1000.0)
    parser.add_argument("--simplify-meters", type=float, default=SIMPLIFY_METERS)
    parser.add_argument("--display-meters", type=float, default=MAP_SIMPLIFY_METERS,
                        help="display geometry tolerance (0 writes a pack without the display sections)")
    parser.add_argument("--grid-cell-degrees", type=float, default=GRID_CELL_DEGREES)
    parser.add_argument("--reuse", action="store_true", help="reuse intermediate work files")
    parser.add_argument("--no-svg", action="store_true", help="skip the visual verification SVG")
    parser.add_argument(
        "--drop-service-subtypes",
        action="store_true",
        help="lossy: drop service=driveway|parking_aisle|drive-through|emergency_access",
    )
    parser.add_argument(
        "--contract-short-edges-meters",
        type=float,
        default=0.0,
        help="lossy: contract edges shorter than this length (0 disables)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    measurements = build(args)
    print("\nBuild complete.", flush=True)
    print(json.dumps(measurements, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
