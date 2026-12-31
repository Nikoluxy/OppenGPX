import Foundation

// Route identity check: the routes and scores of a fixed set of searches (drawings and texts, foot and bicycle, four
// provinces), printed with every number at full precision (bit patterns) and a hash of every route. Two builds that
// search identically print byte-identical output, so a refactoring that must not change behaviour is checked with
// `diff`. `Tools/route_identity.sh` builds this file against a Git revision and against the working tree and compares.
//
// Only long-standing matcher API is used, so the file also compiles against older revisions.
//
//   swiftc -O -swift-version 6 -warnings-as-errors -parse-as-library <sources>/Core/{Routing,Geometry,ShapeMatching,TextShape}/*.swift \
//       Tools/tests/swift/routeidentity/main.swift -o /tmp/ogpx-routeidentity
//   /tmp/ogpx-routeidentity <routing directory> > identity.txt

func hash(_ words: [UInt64]) -> String {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for word in words { h = (h ^ word) &* 0x100_0000_01b3 }
    return String(h, radix: 16)
}

func describe(_ outcome: ShapeMatchOutcome, label: String, text: TextShape? = nil, letterHeight: Double = 0) -> [String] {
    var lines = ["\(label): \(outcome.status.summary)"]
    for result in outcome.routes {
        let edges = hash(result.route.edges.flatMap { [UInt64($0.edgeID), $0.forward ? 1 : 0] })
        let points = hash(result.route.points.flatMap { [$0.latitude.bitPattern, $0.longitude.bitPattern] })
        let components = result.components
        var line = "  rank \(result.rank) score \(result.score.bitPattern) edges \(result.route.edges.count) \(edges) points \(result.route.points.count) \(points)"
        line += " length \(result.route.lengthMeters.bitPattern) cost \(result.route.cost.bitPattern) component \(result.componentID) spurs \(result.spurFixes)"
        line += " placement \(result.placement.center.latitude.bitPattern) \(result.placement.center.longitude.bitPattern) \(result.placement.scale.bitPattern)"
        line += " mean \(components.meanDeviationMeters.bitPattern) hausdorff \(components.hausdorffMeters.bitPattern)"
        if let text {
            let letters = TextLegibility.letters(of: text, result: result, letterHeightMeters: letterHeight)
            line += " letters " + hash(letters.flatMap { [$0.meanDeviationRatio.bitPattern, $0.hausdorffRatio.bitPattern] })
        }
        lines.append(line)
    }
    return lines
}

@main
struct RouteIdentity {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            FileHandle.standardError.write(Data("usage: ogpx-routeidentity <routing directory>\n".utf8))
            exit(2)
        }
        let store = BundledProvincePackStore(directory: URL(fileURLWithPath: arguments[1]))
        var provinces: [String: ShapeMatchProvince] = [:]
        func province(_ code: String) throws -> ShapeMatchProvince {
            if let known = provinces[code] { return known }
            let loaded = ShapeMatchProvince(graph: try store.loadGraph(for: code))
            provinces[code] = loaded
            return loaded
        }
        var out: [String] = []
        // Drawings: the matcher's defaults, as the app searches a drawing (length correction and retries included).
        let drawings: [(String, ShapeTemplate, RoutingProfile, Double)] = [
            ("TR-39", .heart, .foot, 5), ("TR-39", .heart, .bicycle, 5), ("TR-39", .star, .foot, 4), ("TR-12", .circle, .foot, 3),
            ("TR-06", .heart, .foot, 6), ("TR-34", .heart, .foot, 8), ("TR-34", .square, .bicycle, 10),
        ]
        for (code, template, profile, km) in drawings {
            let outcome = try await ShapeMatcher().match(shape: try template.normalizedShape(), province: try province(code), profile: profile,
                                                         size: try ShapeSizing(targetKm: km))
            out += describe(outcome, label: "drawing \(code) \(template) \(profile.kind) \(km) km")
        }
        // Texts: the text settings and the legibility-aware order, as the app searches a text, 500 m letters.
        let texts: [(String, String, RoutingProfile)] = [
            ("TR-39", "ATA", .foot), ("TR-39", "LT", .bicycle), ("TR-06", "ANKARA", .foot), ("TR-34", "FATİH", .foot), ("TR-34", "YAVUZ", .bicycle),
        ]
        for (code, word, profile) in texts {
            let text = try TextShape(word)
            let size = try text.size(.letterHeight(meters: 500))
            let outcome = try await ShapeMatcher(config: ShapeMatchConfig().forText)
                .match(shape: text.shape, province: try province(code), profile: profile, size: size.sizing,
                       rankingPenalty: TextLegibility.defaultRankingPenalty(for: text, letterHeightMeters: size.letterHeightMeters))
            out += describe(outcome, label: "text \(code) \(word) \(profile.kind) 500 m", text: text, letterHeight: size.letterHeightMeters)
        }
        FileHandle.standardOutput.write(Data((out.joined(separator: "\n") + "\n").utf8))
    }
}
