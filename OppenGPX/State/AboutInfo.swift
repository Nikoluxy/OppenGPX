import Foundation

/// `data-version.json` next to the packs: which OSM snapshot the shipped data comes from.
public struct DataVersionInfo: Codable, Equatable, Sendable {
    public let dataVersion: String
    public let osmSnapshot: String
    public let source: String?
    public let formatVersion: Int?

    /// Reads `data-version.json` from the routing directory; nil when missing or unreadable (the About screen then says
    /// "unknown" instead of failing).
    public static func load(directory: URL) -> DataVersionInfo? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("data-version.json")) else { return nil }
        return try? JSONDecoder().decode(DataVersionInfo.self, from: data)
    }
}

/// What the About screen shows: app version, data version and OSM snapshot date.
public struct AboutInfo: Equatable, Sendable {
    public let appVersion: String
    public let build: String
    public let dataVersion: String?
    public let osmSnapshot: String?
    public let formatVersion: Int?

    public init(appVersion: String, build: String, dataVersion: String?, osmSnapshot: String?, formatVersion: Int?) {
        self.appVersion = appVersion
        self.build = build
        self.dataVersion = dataVersion
        self.osmSnapshot = osmSnapshot
        self.formatVersion = formatVersion
    }

    public init(bundle: Bundle = .main, dataVersion: String?, info: DataVersionInfo?) {
        self.init(appVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
                  build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
                  dataVersion: dataVersion ?? info?.dataVersion, osmSnapshot: info?.osmSnapshot, formatVersion: info?.formatVersion)
    }
}

/// The licence texts shown in the About screen: the project `NOTICE`, the full ODbL 1.0 text (data) and the full GPL-3.0 text
/// (code). The app bundle carries copies (`OppenGPX/Resources/Legal/`); `Tools/check.sh` verifies they are identical to `NOTICE`,
/// `LICENSES/ODbL-1.0.txt` and `LICENSE`.
public enum LegalTexts {
    public static let noticeFile = "NOTICE"
    public static let odblFile = "ODbL-1.0"
    public static let gplFile = "GPL-3.0"

    public struct Texts: Equatable, Sendable {
        public let notice: String
        public let odbl: String
        public let gpl: String
    }

    /// Reads the three files from a directory (tests); nil if any is missing or empty.
    public static func load(directory: URL) -> Texts? {
        guard let notice = try? String(contentsOf: directory.appendingPathComponent(noticeFile + ".txt"), encoding: .utf8),
              let odbl = try? String(contentsOf: directory.appendingPathComponent(odblFile + ".txt"), encoding: .utf8),
              let gpl = try? String(contentsOf: directory.appendingPathComponent(gplFile + ".txt"), encoding: .utf8),
              !notice.isEmpty, !odbl.isEmpty, !gpl.isEmpty else { return nil }
        return Texts(notice: notice, odbl: odbl, gpl: gpl)
    }

    /// Reads them from the app bundle (flat or in a `Legal` folder, as Xcode lays resources out).
    public static func bundled(bundle: Bundle = .main) -> Texts? {
        func read(_ name: String) -> String? {
            let url = bundle.url(forResource: name, withExtension: "txt") ?? bundle.url(forResource: name, withExtension: "txt", subdirectory: "Legal")
            return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        guard let notice = read(noticeFile), let odbl = read(odblFile), let gpl = read(gplFile),
              !notice.isEmpty, !odbl.isEmpty, !gpl.isEmpty else { return nil }
        return Texts(notice: notice, odbl: odbl, gpl: gpl)
    }
}
