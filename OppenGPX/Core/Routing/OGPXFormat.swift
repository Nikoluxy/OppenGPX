import Foundation

/// Binary contract for ÖppenGPX routing packs. See `docs/OGPX-FORMAT.md`.
public enum OGPXFormat {
    public static let magic: [UInt8] = [0x4F, 0x47, 0x50, 0x58] // "OGPX"
    public static let currentVersion: UInt16 = 6
    /// Fixed header size in bytes.
    public static let headerSize = 128
    /// Stored coordinate resolution: 1e-6 degrees (~11 cm).
    public static let coordinateScale = 1_000_000.0

    public static let nodeRecordSize = 16
    public static let edgeRecordSize = 21
    public static let adjacencyRecordSize = 8

    /// Boundary section ring header: `uint32 count, int32 lat, int32 lon`.
    public static let boundaryRingHeaderSize = 12

    /// Display sections: coordinates on a 4e-6 degree grid (`displayGridStep` units of 1e-6 degrees).
    public static let displayGridStep = 4
    public static let displayGridScale = coordinateScale / Double(displayGridStep)
    /// The display geometry index holds one `uint32` byte offset per this many edges (and one for the end of the data).
    public static let displayIndexBlock = 64
    /// First byte of an edge's display record when the vertex count does not fit one byte (then a `uint16` count follows).
    public static let displayCountEscape: UInt8 = 0xFF
    /// Display layer header: `uint32 count, int32 originLatitude, int32 originLongitude` (grid units).
    public static let displayLayerHeaderSize = 12

    /// Variable-length geometry records (interior vertices only).
    public static let geometryFirstSize = 6
    public static let geometryDeltaSize = 4
    public static let geometryEscapeSize = 10
    public static let geometryEscapeMarker: Int16 = -32768

    /// Named header field offsets.
    public enum HeaderOffset {
        public static let magic = 0
        public static let formatVersion = 4
        public static let headerSize = 6
        public static let provinceCode = 8
        public static let flags = 10
        public static let dataVersion = 12
        public static let minLatitude = 16
        public static let minLongitude = 20
        public static let maxLatitude = 24
        public static let maxLongitude = 28
        public static let nodeCount = 32
        public static let edgeCount = 36
        public static let adjacencyCount = 40
        public static let geometryByteCount = 44
        public static let gridColumns = 48
        public static let gridRows = 50
        public static let nodesOffset = 52
        public static let edgesOffset = 60
        public static let adjacencyOffset = 68
        public static let geometryOffset = 76
        public static let indexOffset = 84
        /// Byte length of the boundary section (0 without the flag).
        public static let boundaryByteCount = 92
        /// Offset of the boundary section (right after the grid index).
        public static let boundaryOffset = 96
        /// Byte length of the display geometry section (0 without the flag).
        public static let displayGeometryByteCount = 104
        /// Byte length of the display layer section (0 without the flag).
        public static let displayLayerByteCount = 108
        /// Offset of the display geometry section (right after the boundary section).
        public static let displayGeometryOffset = 112
        /// Offset of the display layer section (right after the display geometry section).
        public static let displayLayerOffset = 120
    }

    /// Named node record offsets.
    public enum NodeOffset {
        public static let latitude = 0
        public static let longitude = 3
        public static let firstAdjacency = 6
        public static let adjacencyCount = 10
        public static let componentID = 14
    }

    /// Named edge record offsets.
    public enum EdgeOffset {
        public static let nodeA = 0
        public static let nodeB = 4
        public static let lengthMeters = 8
        public static let geometryOffset = 12
        public static let geometryCount = 16
        public static let flags = 18
        public static let highwayClass = 19
        public static let surfaceClass = 20
    }

    public enum HeaderFlag {
        public static let extendedEdges: UInt16 = 0x0001
        public static let componentIDs: UInt16 = 0x0002
        public static let flatEdgesImplicit: UInt16 = 0x0004
        public static let int16Geometry: UInt16 = 0x0008
        /// Node IDs follow grid-cell order; the index stores only
        /// cell start offsets (no cellNodes array).
        public static let cellOrderedNodes: UInt16 = 0x0010
        /// Optional boundary section (control + display polygon) after the index.
        public static let boundary: UInt16 = 0x0020
        /// Optional: display geometry (3 m) of every edge.
        public static let displayGeometry: UInt16 = 0x0040
        /// Optional: display-only polylines (motorway/trunk, access-rejected, dropped components, border remnants).
        public static let displayLayer: UInt16 = 0x0080
        public static let required: UInt16 =
            extendedEdges | componentIDs | flatEdgesImplicit | int16Geometry | cellOrderedNodes
    }

    public enum EdgeFlag {
        public static let foot: UInt8 = 0x01
        public static let bicycle: UInt8 = 0x02
        public static let oneway: UInt8 = 0x04
        public static let steps: UInt8 = 0x08
        public static let onewayBicycleException: UInt8 = 0x10
        public static let all: UInt8 =
            foot | bicycle | oneway | steps | onewayBicycleException
    }

    /// Stored highway classes; values match `Tools/build_graph.py`.
    public enum HighwayClass: UInt8, CaseIterable, Sendable {
        case unknown = 0
        case motorway = 1
        case trunk = 2
        case primary = 3
        case secondary = 4
        case tertiary = 5
        case residential = 6
        case service = 7
        case livingStreet = 8
        case pedestrian = 9
        case footway = 10
        case path = 11
        case cycleway = 12
        case track = 13
        case steps = 14
        case bridleway = 15
        case unclassified = 16
        case road = 17
        case corridor = 18
    }

    /// Stored surface classes; values match `Tools/build_graph.py`.
    public enum SurfaceClass: UInt8, CaseIterable, Sendable {
        case unknown = 0
        case paved = 1
        case asphalt = 2
        case chipseal = 3
        case concrete = 4
        case concreteLanes = 5
        case concretePlates = 6
        case pavingStones = 7
        case sett = 8
        case cobblestone = 9
        case unhewnCobblestone = 10
        case compacted = 11
        case fineGravel = 12
        case gravel = 13
        case pebblestone = 14
        case unpaved = 15
        case dirt = 16
        case earth = 17
        case ground = 18
        case grass = 19
        case grassPaver = 20
        case sand = 21
        case mud = 22
        case wood = 23
        case metal = 24
        case steppingStones = 25
        case woodchips = 26
        case rock = 27
        case clay = 28
    }
}

/// Why a display-layer polyline is in the pack (its high bits in the stored info byte).
public enum DisplayLayerGroup: UInt8, CaseIterable, Sendable {
    /// Motorway / trunk and their links: never in the routing graph.
    case motorway = 0
    /// Roads the access rules reject (access=no / private, neither foot nor bicycle).
    case access = 1
    /// Edges of the components the pipeline drops.
    case dropped = 2
    /// Road the simplify-then-clip step cut away at the province border.
    case border = 3
}

public enum OGPXError: Error, Equatable, LocalizedError {
    case fileTooSmall
    case badMagic
    case unsupportedFormatVersion(UInt16)
    case unexpectedProvinceCode(expected: UInt16, actual: UInt16)
    case checksumMismatch(expected: String, actual: String)
    case fileSizeMismatch(expected: Int, actual: Int)
    case malformed(String)
    case manifestMissing(URL)
    case provinceNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .fileTooSmall:
            return "The routing pack is too small to contain an OGPX header."
        case .badMagic:
            return "The routing pack does not start with the OGPX magic bytes."
        case let .unsupportedFormatVersion(version):
            return "Unsupported OGPX format version \(version)."
        case let .unexpectedProvinceCode(expected, actual):
            return "Expected province \(expected) but the pack contains \(actual)."
        case let .checksumMismatch(expected, actual):
            return "SHA-256 mismatch (expected \(expected), got \(actual))."
        case let .fileSizeMismatch(expected, actual):
            return "Pack size mismatch (expected \(expected) bytes, got \(actual))."
        case let .malformed(reason):
            return "Malformed OGPX pack: \(reason)"
        case let .manifestMissing(url):
            return "Province manifest not found at \(url.path)."
        case let .provinceNotFound(code):
            return "Province \(code) is not present in the manifest."
        }
    }
}
