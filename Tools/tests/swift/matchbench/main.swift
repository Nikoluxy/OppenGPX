import Foundation

// Shape-matching benchmark, SVG and GPX writer.
//
//   ogpx-matchbench run <routing-dir> <code> <foot|bicycle> <template> [km=5] [mode=routeLength|boundingBox]
//       -> prints status, per-phase timings and the scored routes.
//   ogpx-matchbench loops <routing-dir> <out.json> <method,...>
//       -> real-loop self-check (same loops as ShapeMatcherTests) for each placement method.
//   Environment: METHOD=lattice|distanceField selects the placement method for run/report.
//   ogpx-matchbench report <routing-dir> <out-dir> <km> <profile[:nosvg],...> <code,...> [template,...]
//       -> <out-dir>/<code>-<profile>-<template>.svg (+ best route .gpx) and <out-dir>/timings.json

/// The province with the control polygon stored in the pack.
func loadProvince(store: BundledProvincePackStore, entry: ProvinceManifestEntry, useBoundary: Bool) throws -> ShapeMatchProvince {
    let graph = try store.loadGraph(for: entry.code)
    return useBoundary ? ShapeMatchProvince(graph: graph) : ShapeMatchProvince(graph: graph, boundary: nil)
}

func method(from environment: [String: String]) -> PlacementMethod {
    PlacementMethod(rawValue: environment["METHOD"] ?? "lattice") ?? .lattice
}

func profile(named name: String) -> RoutingProfile { name == "bicycle" ? .bicycle : .foot }

func gpx(name: String, points: [GeoPoint]) -> String {
    var text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    text += "<gpx version=\"1.1\" creator=\"OppenGPX matchbench\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n"
    text += "  <metadata><name>\(name)</name></metadata>\n  <trk><name>\(name)</name><trkseg>\n"
    for p in points { text += String(format: "    <trkpt lat=\"%.7f\" lon=\"%.7f\"/>\n", p.latitude, p.longitude) }
    text += "  </trkseg></trk>\n</gpx>\n"
    return text
}

let palette = ["#4A4F55", "#1B6CA8", "#2E9E5B", "#8E44AD", "#C0392B"]

/// Six-panel SVG: one panel per result (graph in grey, placed shape dashed, route solid) plus a legend.
func svg(title: String, province: ShapeMatchProvince, outcome: ShapeMatchOutcome) -> String {
    let panel = 560.0, gap = 12.0, header = 60.0
    let columns = 3, rowsCount = 2
    let width = Double(columns) * (panel + gap) + gap, height = header + Double(rowsCount) * (panel + gap) + gap
    var out = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(Int(width))\" height=\"\(Int(height))\" font-family=\"Helvetica, Arial, sans-serif\">\n"
    out += "<rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n"
    out += "<text x=\"\(gap)\" y=\"26\" font-size=\"20\" font-weight=\"bold\">\(title)</text>\n"
    out += "<text x=\"\(gap)\" y=\"48\" font-size=\"14\" fill=\"#444\">\(outcome.status.summary) · total \(String(format: "%.2f", outcome.diagnostics.timings.totalSeconds)) s</text>\n"
    let graph = province.graph
    for (index, result) in outcome.routes.prefix(5).enumerated() {
        let col = index % columns, row = index / columns
        let ox = gap + Double(col) * (panel + gap), oy = header + gap + Double(row) * (panel + gap)
        let points = result.route.points + result.placedShape
        let margin = 0.0015
        let minLat = points.map(\.latitude).min()! - margin, maxLat = points.map(\.latitude).max()! + margin
        let minLon = points.map(\.longitude).min()! - margin, maxLon = points.map(\.longitude).max()! + margin
        let k = cos(((minLat + maxLat) / 2) * .pi / 180)
        let spanX = (maxLon - minLon) * k, spanY = maxLat - minLat
        let scale = (panel - 20) / max(spanX, spanY)
        let offsetX = (panel - spanX * scale) / 2, offsetY = (panel - spanY * scale) / 2
        func project(_ p: GeoPoint) -> (Double, Double) {
            (offsetX + (p.longitude - minLon) * k * scale, offsetY + (maxLat - p.latitude) * scale)
        }
        func path(_ pts: [GeoPoint]) -> String {
            pts.enumerated().map { i, p in let (x, y) = project(p); return String(format: "%@%.1f,%.1f", i == 0 ? "M" : "L", x, y) }.joined(separator: " ")
        }
        out += "<g transform=\"translate(\(ox),\(oy))\">\n<clipPath id=\"c\(index)\"><rect width=\"\(panel)\" height=\"\(panel)\"/></clipPath>\n"
        out += "<rect width=\"\(panel)\" height=\"\(panel)\" fill=\"#fafafa\" stroke=\"#ccc\"/>\n<g clip-path=\"url(#c\(index))\">\n"
        // Local graph in grey.
        var d = ""
        for edgeID in 0..<graph.edgeCount {
            let edge = graph.edge(at: edgeID)
            let a = graph.coordinate(at: edge.nodeA), b = graph.coordinate(at: edge.nodeB)
            let inside = { (p: GeoPoint) in p.latitude >= minLat && p.latitude <= maxLat && p.longitude >= minLon && p.longitude <= maxLon }
            guard inside(a) || inside(b) else { continue }
            d += path(edge.geometryCount == 0 ? [a, b] : graph.geometry(forEdge: edgeID)) + " "
        }
        out += "<path d=\"\(d)\" fill=\"none\" stroke=\"#c8c8c8\" stroke-width=\"0.8\"/>\n"
        out += "<path d=\"\(path(result.placedShape))\" fill=\"none\" stroke=\"#111\" stroke-width=\"2\" stroke-dasharray=\"6 5\"/>\n"
        out += "<path d=\"\(path(result.route.points))\" fill=\"none\" stroke=\"\(palette[index])\" stroke-width=\"3.2\" stroke-linejoin=\"round\"/>\n"
        let (sx, sy) = project(result.route.points[0])
        out += "<circle cx=\"\(sx)\" cy=\"\(sy)\" r=\"6\" fill=\"#2E9E5B\" stroke=\"#fff\" stroke-width=\"2\"/>\n</g>\n"
        let c = result.components
        out += String(format: "<text x=\"10\" y=\"22\" font-size=\"15\" font-weight=\"bold\" fill=\"%@\">#%d  score %.1f</text>\n", palette[index], result.rank, result.score)
        out += String(format: "<text x=\"10\" y=\"%.0f\" font-size=\"12\" fill=\"#333\">Fréchet %.0f m (%.0f%%)  Hausdorff %.0f m  length ×%.2f  spurs %d  U-turns %d  %.2f km</text>\n</g>\n",
                      panel - 10, c.frechetMeters, 100 * c.frechetMeters / c.shapeSizeMeters, c.hausdorffMeters, c.lengthRatio,
                      c.spurCount, c.uTurnCount, result.route.lengthMeters / 1000)
    }
    if outcome.routes.isEmpty {
        out += "<text x=\"\(gap)\" y=\"\(header + 40)\" font-size=\"18\" fill=\"#a00\">No routes returned.</text>\n"
    }
    out += "</svg>\n"
    return out
}

func runCase(province: ShapeMatchProvince, profile: RoutingProfile, template: ShapeTemplate, km: Double,
             mode: SizeMode = .routeLength, config: ShapeMatchConfig = ShapeMatchConfig()) async throws -> ShapeMatchOutcome {
    let shape = try template.normalizedShape()
    let sizing = try ShapeSizing(mode: mode, targetKm: km)
    var config = config
    config.placement.method = method(from: ProcessInfo.processInfo.environment)
    return try await ShapeMatcher(config: config).match(shape: shape, province: province, profile: profile, size: sizing)
}

func timingsRow(_ outcome: ShapeMatchOutcome) -> [String: Any] {
    let t = outcome.diagnostics.timings, d = outcome.diagnostics
    return ["status": outcome.status.summary, "routes": outcome.routes.count,
            "scores": outcome.routes.map { (($0.score * 10).rounded() / 10) },
            "prepareS": t.prepareSeconds, "placementS": t.placementSeconds, "alignmentS": t.alignmentSeconds,
            "routingS": t.routingSeconds, "selectionS": t.selectionSeconds, "totalS": t.totalSeconds,
            "candidates": d.candidateCount, "aligned": d.alignedCount, "finalists": d.finalistCount, "routed": d.routedCount,
            "spurFixes": d.spurFixes, "baseStepMeters": d.baseStepMeters, "snapRadiusMeters": d.snapRadiusMeters,
            "componentsConsidered": d.componentsConsidered, "workers": d.workerCount]
}


// MARK: - Real-loop self-check (same loops as ShapeMatcherTests)

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func randomNode(graph: RoutingGraph, rng: inout SplitMix64) -> Int { Int.random(in: 0..<graph.nodeCount, using: &rng) }

/// A real loop A -> B -> C -> A through the main strong component (identical to the test's generator).
func realLoop(graph: RoutingGraph, profile: RoutingProfile, rng: inout SplitMix64) -> Route? {
    let router = Router(graph: graph)
    let strong = graph.strongComponents(for: profile)
    for _ in 0..<400 {
        var a = randomNode(graph: graph, rng: &rng)
        var tries = 0
        while strong.componentID(ofNode: a) != 0 && tries < 200 { a = randomNode(graph: graph, rng: &rng); tries += 1 }
        guard strong.componentID(ofNode: a) == 0 else { continue }
        let pa = graph.coordinate(at: a)
        func nearbyNode(_ from: GeoPoint, _ distance: Double, _ bearing: Double) -> Int? {
            let target = GeoPoint(latitude: from.latitude + distance * cos(bearing) / 111_195,
                                  longitude: from.longitude + distance * sin(bearing) / (111_195 * cos(from.latitude * .pi / 180)))
            return graph.nearestNode(to: target, strongComponents: strong, componentID: 0, maxDistanceMeters: 300)?.nodeID
        }
        let bearing = Double.random(in: 0..<(2 * .pi), using: &rng)
        guard let b = nearbyNode(pa, 1_100, bearing), let c = nearbyNode(pa, 1_100, bearing + .pi / 3) else { continue }
        guard let loop = router.routeThrough(waypoints: [a, b, c, a], profile: profile) else { continue }
        let plane = LocalPlane(origin: pa)
        let pts = loop.points.map(plane.point)
        var area = 0.0
        for i in 0..<(pts.count - 1) { area += pts[i].x * pts[i + 1].y - pts[i + 1].x * pts[i].y }
        area = abs(area) / 2
        let uniqueEdges = Set(loop.edges.map(\.edgeID)).count
        if loop.lengthMeters >= 2_500, loop.lengthMeters <= 8_000, area / (loop.lengthMeters * loop.lengthMeters) >= 0.035,
           Double(uniqueEdges) >= 0.9 * Double(loop.edges.count) { return loop }
    }
    return nil
}

func canvasStrokes(from points: [GeoPoint]) -> [[ShapePoint]] {
    let plane = LocalPlane(origin: points[0])
    let planar = points.map(plane.point)
    let minX = planar.map(\.x).min()!, maxX = planar.map(\.x).max()!
    let minY = planar.map(\.y).min()!, maxY = planar.map(\.y).max()!
    let side = max(maxX - minX, maxY - minY)
    return [planar.map { ShapePoint(x: ($0.x - minX) / side, y: (maxY - $0.y) / side) }]
}

/// (similar to the source loop?, shared edge fraction, Fréchet / size)
func compare(_ result: ShapeMatchResult, with loop: Route, graph: RoutingGraph) -> (similar: Bool, overlap: Double, frechet: Double) {
    let loopEdges = Set(loop.edges.map(\.edgeID))
    var shared = 0.0, loopLength = 0.0
    for edge in loopEdges { loopLength += graph.edgeLength(at: edge) }
    for edge in Set(result.route.edges.map(\.edgeID)) where loopEdges.contains(edge) { shared += graph.edgeLength(at: edge) }
    let plane = LocalPlane(origin: loop.points[0])
    let a = ShapeNormalizer.resample(loop.points.map(plane.point), count: 160)
    let b = ShapeNormalizer.resample(result.route.points.map(plane.point), count: 160)
    let size = max(a.map(\.x).max()! - a.map(\.x).min()!, a.map(\.y).max()! - a.map(\.y).min()!)
    var best = Double.infinity
    for shift in stride(from: 0, to: 160, by: 8) {
        best = min(best, PlanarGeometry.discreteFrechet(a, Array(b[shift...] + b[..<shift])))
    }
    let overlap = shared / loopLength
    return (overlap >= 0.4 || best / size <= 0.12, overlap, best / size)
}

func sourceScore(loop: Route, shape: NormalizedShape, sizing: ShapeSizing, graph: RoutingGraph, profile: RoutingProfile) -> Double? {
    let plane = LocalPlane(origin: loop.points[0])
    let planar = loop.points.map(plane.point)
    let center = plane.geo(ShapePoint(x: (planar.map(\.x).min()! + planar.map(\.x).max()!) / 2,
                                      y: (planar.map(\.y).min()! + planar.map(\.y).max()!) / 2))
    let router = Router(graph: graph)
    let strong = graph.strongComponents(for: profile)
    let config = ShapeMatchConfig()
    let meters = shape.scaledPoints(sizing: sizing)
    let size = max(meters.map(\.x).max()! - meters.map(\.x).min()!, meters.map(\.y).max()! - meters.map(\.y).min()!)
    let snap = config.alignment.snapRadius(shapeSizeMeters: size)
    let tangents = ShapeAligner.tangents(of: meters, jumpSegments: shape.jumpSegments)
    guard let aligned = ShapeAligner.align(PlacementCandidate(index: 0, center: center, scale: 1), shapeMeters: meters,
                                           tangents: tangents, graph: graph, strong: strong, components: [0],
                                           snapRadius: snap, config: config.alignment),
          let scored = ShapeMatcher.routeAndScore(aligned, index: 0, shape: shape, shapeMeters: meters, tangents: tangents,
                                                  totalLength: shape.totalLengthMeters(sizing: sizing), snapRadius: snap,
                                                  router: router, strong: strong, profile: profile,
                                                  workspace: router.makeWorkspace(), config: config) else { return nil }
    return scored.components.score
}

func runLoops(store: BundledProvincePackStore, entries: [ProvinceManifestEntry], outPath: String, methods: [PlacementMethod]) async throws {
    var rows: [[String: Any]] = []
    for (code, profileName, loops) in [("TR-39", "foot", 5), ("TR-06", "foot", 5), ("TR-34", "foot", 5),
                                       ("TR-39", "bicycle", 4), ("TR-06", "bicycle", 4), ("TR-34", "bicycle", 4)] {
        let entry = entries.first { $0.code == code }!
        let profile = profileName == "bicycle" ? RoutingProfile.bicycle : .foot
        let province = ShapeMatchProvince(graph: try store.loadGraph(for: code))
        let graph = province.graph
        var rng = SplitMix64(seed: 0x10_0F ^ UInt64(entry.plate) ^ (profile.kind == .foot ? 0 : 0xB1))
        for loopIndex in 0..<loops {
            guard let loop = realLoop(graph: graph, profile: profile, rng: &rng) else { continue }
            let shape = try ShapeNormalizer.normalize(strokes: canvasStrokes(from: loop.points))
            let sizing = try ShapeSizing(targetKm: min(max(loop.lengthMeters / 1000, 1), 30))
            guard let source = sourceScore(loop: loop, shape: shape, sizing: sizing, graph: graph, profile: profile) else { continue }
            // Neighbourhood box around the loop (same as the test).
            let plane = LocalPlane(origin: loop.points[0])
            let planar = loop.points.map(plane.point)
            let minX = planar.map(\.x).min()!, maxX = planar.map(\.x).max()!
            let minY = planar.map(\.y).min()!, maxY = planar.map(\.y).max()!
            let margin = 0.7 * max(maxX - minX, maxY - minY) + 200
            let box = ProvinceBoundary(polygons: [[[plane.geo(ShapePoint(x: minX - margin, y: minY - margin)),
                                                     plane.geo(ShapePoint(x: maxX + margin, y: minY - margin)),
                                                     plane.geo(ShapePoint(x: maxX + margin, y: maxY + margin)),
                                                     plane.geo(ShapePoint(x: minX - margin, y: maxY + margin))]]])
            for method in methods {
                var config = ShapeMatchConfig()
                config.placement.method = method
                let environment = ProcessInfo.processInfo.environment      // overrides of the configuration
                if let k = environment["REFINE_K"].flatMap(Int.init) { config.alignment.refineCandidateCount = k }
                if let f = environment["FINALISTS"].flatMap(Int.init) { config.alignment.finalistCount = f }
                let matcher = ShapeMatcher(config: config)
                let outcome = try await matcher.match(shape: shape, province: province, profile: profile, size: sizing)
                var localConfig = config
                localConfig.placement.baseStepMeters = 200
                localConfig.placement.sparseStepFactor = 1; localConfig.placement.mediumStepFactor = 1
                let local = try await ShapeMatcher(config: localConfig).match(
                    shape: shape, province: ShapeMatchProvince(graph: graph, boundary: box), profile: profile, size: sizing)
                var row: [String: Any] = ["province": code, "profile": profileName, "loop": loopIndex, "method": method.rawValue,
                                          "loopKm": loop.lengthMeters / 1000, "sourceScore": source,
                                          "seconds": outcome.diagnostics.timings.totalSeconds]
                if let best = outcome.routes.first {
                    let c = compare(best, with: loop, graph: graph)
                    row["provinceBest"] = best.score
                    row["provinceAsGood"] = c.similar || best.score >= source - 8
                    row["provinceSamePlace"] = c.similar
                } else { row["provinceBest"] = 0.0; row["provinceAsGood"] = false; row["provinceSamePlace"] = false }
                if let best = local.routes.first {
                    let c = compare(best, with: loop, graph: graph)
                    row["neighbourhoodBest"] = best.score
                    row["neighbourhoodSameLoop"] = c.similar
                    row["neighbourhoodSameOrBetter"] = c.similar || best.score >= source - 8
                } else { row["neighbourhoodBest"] = 0.0; row["neighbourhoodSameLoop"] = false; row["neighbourhoodSameOrBetter"] = false }
                rows.append(row)
                print(String(format: "%@ %@ loop %d %@: source %.1f | province best %.1f (as good %@, same place %@, %.2f s) | neighbourhood best %.1f (same loop %@)",
                             code, profileName, loopIndex, method.rawValue, source, row["provinceBest"] as! Double,
                             "\(row["provinceAsGood"]!)", "\(row["provinceSamePlace"]!)", outcome.diagnostics.timings.totalSeconds,
                             row["neighbourhoodBest"] as! Double, "\(row["neighbourhoodSameLoop"]!)"))
            }
        }
    }
    try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: outPath))
}

@main
struct MatchBench {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else { print("usage: ogpx-matchbench run|report ..."); exit(2) }
        let store = BundledProvincePackStore(directory: URL(fileURLWithPath: args[2]))
        let entries = try store.availableProvinces()
        func entry(_ code: String) -> ProvinceManifestEntry { entries.first { $0.code == code }! }

        if args[1] == "loops" {
            let methods = args[4].split(separator: ",").map { PlacementMethod(rawValue: String($0))! }
            try await runLoops(store: store, entries: entries, outPath: args[3], methods: methods)
        } else if args[1] == "run" {
            let code = args[3]
            let prof = profile(named: args[4])
            let template = ShapeTemplate(rawValue: args[5])!
            let km = args.count > 6 ? Double(args[6])! : 5
            let mode = args.count > 7 ? SizeMode(rawValue: args[7])! : .routeLength
            let province = try loadProvince(store: store, entry: entry(code), useBoundary: true)
            for run in 1...2 {
                let outcome = try await runCase(province: province, profile: prof, template: template, km: km, mode: mode)
                let t = outcome.diagnostics.timings
                print("run \(run): \(outcome.status.summary)")
                print(String(format: "  prepare %.3f  placement %.3f  alignment %.3f  routing %.3f  selection %.3f  total %.3f s",
                             t.prepareSeconds, t.placementSeconds, t.alignmentSeconds, t.routingSeconds, t.selectionSeconds, t.totalSeconds))
                let d = outcome.diagnostics
                print("  candidates \(d.candidateCount) (step \(Int(d.baseStepMeters)) m) aligned \(d.alignedCount) finalists \(d.finalistCount) routed \(d.routedCount) above-min \(d.scoredAboveMinimum) spurFixes \(d.spurFixes) snap \(Int(d.snapRadiusMeters)) m comps \(d.componentsConsidered)")
                if run == 2 {
                    for r in outcome.routes {
                        let c = r.components
                        print(String(format: "  #%d score %.1f  F %.0f m (%.1f%%)  H %.0f m  length x%.2f  spurs %d (%.0f m) uturns %d  closure %@  route %.2f km  center %.4f,%.4f x%.1f comp %d fixes %d",
                                     r.rank, r.score, c.frechetMeters, 100 * c.frechetMeters / c.shapeSizeMeters, c.hausdorffMeters, c.lengthRatio,
                                     c.spurCount, c.spurLengthMeters, c.uTurnCount, c.closureGapMeters.map { String(format: "%.0f m", $0) } ?? "-",
                                     r.route.lengthMeters / 1000, r.placement.center.latitude, r.placement.center.longitude, r.placement.scale,
                                     r.componentID, r.spurFixes))
                    }
                }
            }
        } else if args[1] == "report" {
            let outDir = URL(fileURLWithPath: args[3])
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let km = Double(args[4])!
            // "bicycle:nosvg" writes the GPX and timings but no SVG for that profile.
            let profileSpecs = args[5].split(separator: ",").map(String.init)
            let profiles = profileSpecs.map { String($0.split(separator: ":")[0]) }
            let drawSVG = Dictionary(uniqueKeysWithValues: profileSpecs.map { (String($0.split(separator: ":")[0]), !$0.hasSuffix(":nosvg")) })
            let codes = args[6].split(separator: ",").map(String.init)
            let templates = args.count > 7 ? args[7].split(separator: ",").map { ShapeTemplate(rawValue: String($0))! } : ShapeTemplate.allCases
            var rows: [[String: Any]] = []
            for code in codes {
                let province = try loadProvince(store: store, entry: entry(code), useBoundary: true)
                for profileName in profiles {
                    _ = try await runCase(province: province, profile: profile(named: profileName), template: .circle, km: km)   // warm-up (page-in, components)
                    for template in templates {
                        let outcome = try await runCase(province: province, profile: profile(named: profileName), template: template, km: km)
                        let base = "\(code)-\(profileName)-\(template.rawValue)"
                        let title = "\(entry(code).nameEn) (\(code)) · \(profileName) · \(template.rawValue) · \(Int(km)) km"
                        if drawSVG[profileName] == true {
                            try svg(title: title, province: province, outcome: outcome).write(to: outDir.appendingPathComponent("\(base).svg"), atomically: true, encoding: .utf8)
                        }
                        if let best = outcome.routes.first {
                            try gpx(name: "\(base) best (score \(Int(best.score)))", points: best.route.points)
                                .write(to: outDir.appendingPathComponent("\(base)-best.gpx"), atomically: true, encoding: .utf8)
                        }
                        var row = timingsRow(outcome)
                        row["province"] = code; row["profile"] = profileName; row["template"] = template.rawValue; row["km"] = km
                        rows.append(row)
                        print(String(format: "%@ %@ %@: %@ best %@ total %.2f s", code, profileName, template.rawValue, outcome.status.summary,
                                     outcome.routes.first.map { String(format: "%.1f", $0.score) } ?? "-", outcome.diagnostics.timings.totalSeconds))
                    }
                }
            }
            try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
                .write(to: outDir.appendingPathComponent("timings.json"))
        }
    }
}
