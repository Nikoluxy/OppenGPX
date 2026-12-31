import Foundation

/// Why the bundled data (manifest or a province pack) could not be used. Split in two on purpose: `kind` and `fileName`
/// are all a Release build shows (a localized error kind and the file's bare name); `developerDetail` is the raw error
/// text, which can contain full paths (and so the user's name) and system messages, and is shown in Debug builds only.
public struct DataProblem: Equatable, Sendable, Error {
    public enum Kind: String, CaseIterable, Sendable {
        case missingFile, unreadable, damaged, unsupportedFormat, unknown

        public var catalogKey: String { "error.kind." + rawValue }
    }

    public let kind: Kind
    /// A bare file name ("tr-39-kirklareli.ogpx", "provinces.json"), never a path.
    public let fileName: String?
    public let developerDetail: String

    public init(kind: Kind, fileName: String?, developerDetail: String) {
        self.kind = kind
        self.fileName = Self.bareFileName(fileName)
        self.developerDetail = developerDetail
    }

    /// Classifies a thrown error. A `DataProblem` passes through unchanged.
    public init(error: any Error, fileName: String?) {
        if let problem = error as? DataProblem {
            self = problem
        } else {
            self.init(kind: Self.kind(of: error), fileName: fileName, developerDetail: "\(error)")
        }
    }

    /// The diagnostic line of the error screen: the localized kind and the file name; the developer text is appended only
    /// when asked for (`BuildFlavor.showsDeveloperDetail`).
    public func diagnostic(_ l10n: L10n, includingDeveloperDetail: Bool) -> String {
        var text = l10n.string(kind.catalogKey)
        if let fileName { text += " (\(fileName))" }
        if includingDeveloperDetail, !developerDetail.isEmpty { text += "\n" + developerDetail }
        return text
    }

    static func kind(of error: any Error) -> Kind {
        if let packError = error as? OGPXError {
            switch packError {
            case .manifestMissing: return .missingFile
            case .unsupportedFormatVersion: return .unsupportedFormat
            case .fileTooSmall, .badMagic, .unexpectedProvinceCode, .checksumMismatch, .fileSizeMismatch, .malformed,
                 .provinceNotFound:
                return .damaged
            }
        }
        if error is DecodingError { return .damaged }
        let system = error as NSError
        switch system.domain {
        case NSCocoaErrorDomain:
            if system.code == NSFileNoSuchFileError || system.code == NSFileReadNoSuchFileError { return .missingFile }
            if system.code == NSFileReadCorruptFileError { return .damaged }
            return (NSFileReadUnknownError...NSFileReadUnknownStringEncodingError).contains(system.code) ? .unreadable : .unknown
        case NSPOSIXErrorDomain:
            return system.code == Int(ENOENT) ? .missingFile : .unreadable
        default:
            return .unknown
        }
    }

    /// The last path component, and only if it looks like one of our data file names (ASCII letters, digits, `.`, `_`, `-`).
    static func bareFileName(_ name: String?) -> String? {
        guard let name else { return nil }
        let last = (name as NSString).lastPathComponent
        let allowed = last.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
        return allowed && !last.isEmpty && last != "." && last != ".." ? last : nil
    }
}

/// Which build this is, for the few places where Debug builds show more.
public enum BuildFlavor {
    /// Raw error text (paths, system messages) is shown in Debug builds only.
    public static var showsDeveloperDetail: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}
