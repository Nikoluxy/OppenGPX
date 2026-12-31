import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// GPX (`com.topografix.gpx`, declared by macOS; falls back to a plain XML type on a system that does not know it).
    static let gpx = UTType("com.topografix.gpx") ?? UTType(filenameExtension: "gpx") ?? .xml
}

/// The save panel's document: the finished GPX bytes (built by `GPXExportModel.makeFile`). Reading is not supported; the app
/// only exports.
struct GPXDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.gpx]
    static let writableContentTypes: [UTType] = [.gpx]

    var file: GPXFile

    init(file: GPXFile) { self.file = file }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        file = GPXFile(data: data, filename: configuration.file.filename ?? "OppenGPX.gpx", pointCount: 0)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: file.data)
    }
}
