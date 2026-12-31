import Foundation
import Observation

public enum GPXError: Error, Equatable, Sendable {
    case tooFewPoints(Int)
    case invalidCoordinate
}

/// A finished GPX file: the bytes to save and the suggested file name.
public struct GPXFile: Equatable, Sendable {
    public let data: Data
    /// With the `.gpx` extension.
    public let filename: String
    /// Points written (consecutive duplicates removed).
    public let pointCount: Int

    /// The name without the extension (what the save panel's name field shows).
    public var baseName: String { (filename as NSString).deletingPathExtension }

    public static let empty = GPXFile(data: Data(), filename: "OppenGPX.gpx", pointCount: 0)
}

/// Builds GPX 1.1 (`trk` / `trkseg` / `trkpt`, no elevation). The file describes a route, not an activity: it never carries
/// a `<time>` anywhere. Pure and locale-independent: numbers are written with a decimal point.
public enum GPXBuilder {
    /// Decimal places of latitude/longitude (1e-6 degrees is about 0.11 m, the precision of the packs).
    public static let coordinateDigits = 6
    public static let creator = "ÖppenGPX"
    public static let licenseURL = "https://opendatacommons.org/licenses/odbl/1-0/"

    /// - Parameters:
    ///   - points: the route; consecutive points that print identically are written once.
    ///   - name: track name.
    public static func build(points: [GeoPoint], name: String, filename: String = "OppenGPX.gpx") throws -> GPXFile {
        for point in points where !(point.latitude.isFinite && point.longitude.isFinite
                                    && abs(point.latitude) <= 90 && abs(point.longitude) <= 180) {
            throw GPXError.invalidCoordinate
        }
        // Drop consecutive points that print identically (a spur turn-around, a connector joint).
        var unique: [GeoPoint] = []
        unique.reserveCapacity(points.count)
        for point in points {
            if let last = unique.last, text(last.latitude) == text(point.latitude), text(last.longitude) == text(point.longitude) { continue }
            unique.append(point)
        }
        guard unique.count >= 2 else { throw GPXError.tooFewPoints(unique.count) }

        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<gpx version=\"1.1\" creator=\"\(escape(creator))\" xmlns=\"http://www.topografix.com/GPX/1/1\" "
        xml += "xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" "
        xml += "xsi:schemaLocation=\"http://www.topografix.com/GPX/1/1 http://www.topografix.com/GPX/1/1/gpx.xsd\">\n"
        xml += "  <metadata>\n    <name>\(escape(name))</name>\n"
        xml += "    <copyright author=\"OpenStreetMap contributors\"><license>\(licenseURL)</license></copyright>\n"
        xml += "  </metadata>\n"
        xml += "  <trk>\n    <name>\(escape(name))</name>\n    <trkseg>\n"
        for point in unique {
            xml += "      <trkpt lat=\"\(text(point.latitude))\" lon=\"\(text(point.longitude))\"></trkpt>\n"
        }
        xml += "    </trkseg>\n  </trk>\n</gpx>\n"
        return GPXFile(data: Data(xml.utf8), filename: filename, pointCount: unique.count)
    }

    /// A coordinate with `coordinateDigits` decimals and a decimal point, whatever the system locale ("-0.000000" is "0.000000").
    static func text(_ value: Double) -> String {
        let formatted = String(format: "%.\(coordinateDigits)f", locale: nil, value)
        return formatted.hasPrefix("-") && Double(formatted) == 0 ? String(formatted.dropFirst()) : formatted
    }

    static func escape(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default: result.append(character)
            }
        }
        return result
    }
}

/// File names: `OppenGPX-<Province ASCII>-<YYYY-MM-DD>.gpx`.
public enum GPXFilename {
    private static let turkishToASCII: [Character: String] = [
        "ı": "i", "İ": "I", "ş": "s", "Ş": "S", "ğ": "g", "Ğ": "G", "ü": "u", "Ü": "U", "ö": "o", "Ö": "O", "ç": "c", "Ç": "C",
        "â": "a", "Â": "A", "î": "i", "Î": "I", "û": "u", "Û": "U",
    ]

    /// Letters and digits only, Turkish letters transliterated ("Kırklareli" -> "Kirklareli", "Hakkâri" -> "Hakkari"); anything
    /// else (spaces, hyphens, apostrophes) is dropped. Never empty ("Province" as the last resort).
    public static func ascii(_ name: String) -> String {
        var result = ""
        for character in name {
            if let mapped = turkishToASCII[character] { result += mapped; continue }
            let folded = String(character).folding(options: [.diacriticInsensitive], locale: nil)
            for scalar in folded.unicodeScalars where scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar)) {
                result.unicodeScalars.append(scalar)
            }
        }
        return result.isEmpty ? "Province" : result
    }

    /// `date` is formatted as a calendar date in `calendar` (the user's day by default).
    public static func make(provinceName: String, date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let day = String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
        return "OppenGPX-\(ascii(provinceName))-\(day).gpx"
    }
}

/// Why saving the exported file failed, as far as a Release build says it: one short localized reason and nothing else
/// (the system's own text can name folders).
public enum SaveFailureReason: String, CaseIterable, Sendable {
    case noPermission, diskFull, readOnlyVolume, other

    public var catalogKey: String { "export.error.reason." + rawValue }

    /// Looks at the error and its underlying errors. A read-only volume or a full disk anywhere in that chain wins over
    /// a plain permission error.
    public init(error: any Error) {
        var found = Set<SaveFailureReason>()
        var next: NSError? = error as NSError
        var depth = 0
        while let current = next, depth < 8 {
            if let reason = Self.reason(domain: current.domain, code: current.code) { found.insert(reason) }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        self = [.readOnlyVolume, .diskFull, .noPermission].first(where: found.contains) ?? .other
    }

    private static func reason(domain: String, code: Int) -> SaveFailureReason? {
        switch (domain, code) {
        case (NSCocoaErrorDomain, NSFileWriteNoPermissionError), (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
            .noPermission
        case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError), (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)):
            .diskFull
        case (NSCocoaErrorDomain, NSFileWriteVolumeReadOnlyError), (NSPOSIXErrorDomain, Int(EROFS)):
            .readOnlyVolume
        default:
            nil
        }
    }
}

/// The state of the export sheet: whether it is shown and the result of the last save. Builds the file for the selected route.
@MainActor
@Observable
public final class GPXExportModel {
    public var isPresented = false
    public private(set) var lastSavedURL: URL?
    /// Set when saving failed: the reason every build shows.
    public private(set) var lastFailureReason: SaveFailureReason?
    /// The system's message for the same failure; shown only in Debug builds (`BuildFlavor.showsDeveloperDetail`).
    public private(set) var lastErrorDetail: String?

    public init() {}

    /// Opens the sheet with no previous result.
    public func present() {
        lastSavedURL = nil
        clearFailure()
        isPresented = true
    }

    public func dismiss() { isPresented = false }

    /// The suggested file name: the province and today's date.
    public func fileName(request: MatchRequest, now: Date = Date(), calendar: Calendar = .current) -> String {
        GPXFilename.make(provinceName: request.provinceName, date: now, calendar: calendar)
    }

    /// Builds the file for `item`.
    public func makeFile(item: RouteResultItem, request: MatchRequest, now: Date = Date(), calendar: Calendar = .current) throws -> GPXFile {
        let kilometers = String(format: "%.1f", locale: nil, item.lengthKilometers)
        let name = "ÖppenGPX \(request.provinceName) \(kilometers) km #\(item.rank)"
        return try GPXBuilder.build(points: item.route, name: name, filename: fileName(request: request, now: now, calendar: calendar))
    }

    public func didSave(to url: URL) {
        lastSavedURL = url
        clearFailure()
    }

    public func didFail(_ error: any Error) {
        lastFailureReason = SaveFailureReason(error: error)
        lastErrorDetail = error.localizedDescription
    }

    /// Back to the form after a save ("save another file").
    public func startAnother() {
        lastSavedURL = nil
        clearFailure()
    }

    private func clearFailure() {
        lastFailureReason = nil
        lastErrorDetail = nil
    }
}
