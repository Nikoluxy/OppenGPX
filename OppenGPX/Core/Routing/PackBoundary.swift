import Foundation

/// The province outlines stored in a pack: the control polygon (used
/// for matching, about 2 m simplification) and the display polygon (map, about
/// 30 m). Both are polygons -> rings -> points; the first ring of a polygon is
/// the outer boundary, the others are holes. Rings are implicitly closed (the
/// closing point is not repeated). Coordinates are exact multiples of 1e-6 degrees.
public struct PackBoundary: Sendable, Equatable {
    public typealias Polygons = [[[GeoPoint]]]
    public let control: Polygons
    public let display: Polygons
}

extension RoutingGraph {
    /// Whether the pack carries a boundary section.
    public var hasBoundary: Bool { header.boundaryByteCount > 0 }

    /// Decodes the boundary section (nil for a pack without one). The decoding
    /// walks the compact int16 delta records (same escape rule as edge geometry)
    /// and validates every length, so malformed packs throw instead of trapping.
    public func readBoundary() throws -> PackBoundary? {
        guard hasBoundary else { return nil }
        let start = header.boundaryOffset
        let total = header.boundaryByteCount
        guard total >= 8 else { throw OGPXError.malformed("boundary section too small") }
        let controlLength = Int(u32(start))
        let displayLength = Int(u32(start + 4))
        guard 8 + controlLength + displayLength == total else {
            throw OGPXError.malformed("boundary block lengths do not add up")
        }
        let control = try decodeBoundaryBlock(from: start + 8, length: controlLength)
        let display = try decodeBoundaryBlock(from: start + 8 + controlLength, length: displayLength)
        return PackBoundary(control: control, display: display)
    }

    private func decodeBoundaryBlock(from start: Int, length: Int) throws -> PackBoundary.Polygons {
        let end = start + length
        var position = start
        func need(_ bytes: Int) throws {
            guard position + bytes <= end else { throw OGPXError.malformed("boundary block is truncated") }
        }
        try need(2)
        let partCount = Int(u16(position)); position += 2
        var parts: PackBoundary.Polygons = []
        parts.reserveCapacity(partCount)
        for _ in 0..<partCount {
            try need(2)
            let ringCount = Int(u16(position)); position += 2
            var rings: [[GeoPoint]] = []
            for _ in 0..<ringCount {
                try need(OGPXFormat.boundaryRingHeaderSize)
                let count = Int(u32(position))
                var latitude = Int(Int32(bitPattern: u32(position + 4)))
                var longitude = Int(Int32(bitPattern: u32(position + 8)))
                position += OGPXFormat.boundaryRingHeaderSize
                guard count >= 3, count <= (end - position) / OGPXFormat.geometryDeltaSize + 1 else {
                    throw OGPXError.malformed("invalid boundary ring length")
                }
                var ring: [GeoPoint] = []
                ring.reserveCapacity(count)
                ring.append(GeoPoint(latitude: Double(latitude) / OGPXFormat.coordinateScale,
                                     longitude: Double(longitude) / OGPXFormat.coordinateScale))
                for _ in 1..<count {
                    try need(OGPXFormat.geometryDeltaSize)
                    let deltaLatitude = Int16(bitPattern: u16(position))
                    if deltaLatitude == OGPXFormat.geometryEscapeMarker {
                        try need(OGPXFormat.geometryEscapeSize)
                        latitude += Int(Int32(bitPattern: u32(position + 2)))
                        longitude += Int(Int32(bitPattern: u32(position + 6)))
                        position += OGPXFormat.geometryEscapeSize
                    } else {
                        latitude += Int(deltaLatitude)
                        longitude += Int(Int16(bitPattern: u16(position + 2)))
                        position += OGPXFormat.geometryDeltaSize
                    }
                    ring.append(GeoPoint(latitude: Double(latitude) / OGPXFormat.coordinateScale,
                                         longitude: Double(longitude) / OGPXFormat.coordinateScale))
                }
                rings.append(ring)
            }
            parts.append(rings)
        }
        guard position == end else { throw OGPXError.malformed("boundary block has trailing bytes") }
        return parts
    }
}
