import Foundation

// Router benchmark and SVG renderer.
//
//   ogpx-routebench bench <routing-dir> <code> [pairs=1000] [minM=1000] [maxM=5000] [seed=1]
//       -> JSON with timing / expanded-state statistics per profile.
//   ogpx-routebench components <routing-dir> <code> [repeats=1]
//       -> JSON: profile-component computation time / memory / counts per profile.
//   ogpx-routebench svg <routing-dir> <code> <out-prefix> [count=3] [minM=1500] [maxM=4000] [seed=7]
//       -> <out-prefix>-N.svg, foot (dark grey) and bicycle (blue) routes over the local graph.

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func randomPair(graph: RoutingGraph, range: ClosedRange<Double>, rng: inout SplitMix64) -> (Int, Int)? {
    for _ in 0..<500 {
        let start = Int.random(in: 0..<graph.nodeCount, using: &rng)
        let component = graph.componentID(ofNode: start)
        let p = graph.coordinate(at: start)
        let distance = Double.random(in: range, using: &rng)
        let bearing = Double.random(in: 0..<(2 * .pi), using: &rng)
        let q = GeoPoint(latitude: p.latitude + distance * cos(bearing) / 111_195.0,
                         longitude: p.longitude + distance * sin(bearing) / (111_195.0 * cos(p.latitude * .pi / 180)))
        guard let target = graph.nearestNode(to: q, inComponent: component) else { continue }
        let actual = GeoMath.haversineMeters(p, graph.coordinate(at: target.nodeID))
        if range.contains(actual) { return (start, target.nodeID) }
    }
    return nil
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))]
}

func residentBytes() -> Int {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.resident_size) : -1
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    FileHandle.standardError.write("usage: ogpx-routebench bench|svg <routing-dir> <code> ...\n".data(using: .utf8)!)
    exit(2)
}
let mode = args[1]
let store = BundledProvincePackStore(directory: URL(fileURLWithPath: args[2]))
let code = args[3]
let graph = try store.loadGraph(for: code)
let router = Router(graph: graph)

if mode == "components" {
    // Fresh graph per measurement so the lazy cache starts empty.
    let repeats = args.count > 4 ? Int(args[4])! : 1
    var payload: [String: Any] = ["province": code, "nodes": graph.nodeCount, "edges": graph.edgeCount]
    for profile in [RoutingProfile.foot, .bicycle] {
        var times: [Double] = []
        var components: ProfileComponents?
        var residentDelta = 0
        for run in 0..<repeats {
            let fresh = try store.loadGraph(for: code)
            _ = fresh.coordinate(at: 0)
            let before = residentBytes()
            let t0 = now()
            let result = fresh.profileComponents(for: profile)
            times.append(Double(now() - t0) / 1e6)
            if run == 0 { residentDelta = residentBytes() - before }
            components = result
        }
        let t1 = now()
        _ = graph.profileComponents(for: profile)          // first call on the shared graph
        let cachedStart = now()
        _ = graph.profileComponents(for: profile)
        let cachedNs = now() - cachedStart
        _ = t1
        // Strong components (directed): fresh graph so the cache starts empty; weak part pre-warmed.
        var strongTimes: [Double] = []
        var strongRSS = 0
        var strongResult: StrongComponents?
        for run in 0..<repeats {
            let fresh = try store.loadGraph(for: code)
            _ = fresh.profileComponents(for: profile)
            let before = residentBytes()
            let t0 = now()
            let result = fresh.strongComponents(for: profile)
            strongTimes.append(Double(now() - t0) / 1e6)
            if run == 0 { strongRSS = residentBytes() - before }
            strongResult = result
        }
        strongTimes.sort()
        times.sort()
        let c = components!
        let sc = strongResult!
        payload[profile.kind.rawValue] = [
            "computeMillisecondsMedian": percentile(times, 0.5), "computeMillisecondsMin": times.first!,
            "computeMillisecondsMax": times.last!, "repeats": repeats,
            "componentIDArrayBytes": c.allocatedBytes, "residentDeltaBytesFirstRun": residentDelta,
            "components": c.count, "usableNodes": c.usableNodeCount, "totalNodes": c.nodeCount,
            "largestComponentNodes": c.sizes.first ?? 0,
            "nodesInComponentsBelow20Nodes": c.sizes.filter { $0 < 20 }.reduce(0, +),
            "cachedLookupNanoseconds": cachedNs,
            "strongComputeMillisecondsMedian": percentile(strongTimes, 0.5), "strongComputeMillisecondsMin": strongTimes.first!,
            "strongComputeMillisecondsMax": strongTimes.last!, "strongResidentDeltaBytesFirstRun": strongRSS,
            "strongComponents": sc.count, "strongIsSymmetric": sc.isSymmetric,
            "strongLargestNodes": sc.sizes.first ?? 0, "strongPersistentBytes": sc.allocatedBytes,
        ] as [String: Any]
    }
    print(String(data: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted]),
                 encoding: .utf8)!)
} else if mode == "bench" {
    let pairCount = args.count > 4 ? Int(args[4])! : 1_000
    let minM = args.count > 5 ? Double(args[5])! : 1_000
    let maxM = args.count > 6 ? Double(args[6])! : 5_000
    var rng = SplitMix64(state: args.count > 7 ? UInt64(args[7])! : 1)
    var pairs: [(Int, Int)] = []
    while pairs.count < pairCount, let pair = randomPair(graph: graph, range: minM...maxM, rng: &rng) {
        pairs.append(pair)
    }
    let allocStart = now()
    let workspace = router.makeWorkspace()
    let allocMs = Double(now() - allocStart) / 1e6

    // Profile components are computed lazily on first use; time it separately so the
    // per-route statistics below measure steady-state routing only.
    var componentMs: [String: Double] = [:]
    for profile in [RoutingProfile.foot, .bicycle] {
        let t0 = now()
        _ = graph.profileComponents(for: profile)
        _ = graph.strongComponents(for: profile)
        componentMs[profile.kind.rawValue] = Double(now() - t0) / 1e6
    }
    var payload: [String: Any] = [
        "province": code, "nodes": graph.nodeCount, "edges": graph.edgeCount,
        "profileComponentsMilliseconds": componentMs,
        "pairs": pairs.count, "straightLineRangeMeters": [minM, maxM],
        "workspaceAllocMilliseconds": allocMs, "workspaceBytes": workspace.allocatedBytes,
        "sameComponentPairs": true,
    ]
    for profile in [RoutingProfile.foot, .bicycle] {
        // Warm-up (page in the mapped file) on a separate pass.
        for pair in pairs.prefix(50) { _ = router.route(from: pair.0, to: pair.1, profile: profile, workspace: workspace) }
        var times: [Double] = []
        var successTimes: [Double] = []
        var unreachableTimes: [Double] = []
        var expanded: [Double] = []
        var lengths: [Double] = []
        var detours: [Double] = []
        var unreachable = 0
        var otherFailures = 0
        let totalStart = now()
        for pair in pairs {
            let t0 = now()
            let result = router.findRoute(from: pair.0, to: pair.1, profile: profile, workspace: workspace)
            let elapsed = Double(now() - t0) / 1e6
            switch result {
            case let .success(route):
                times.append(elapsed)
                successTimes.append(elapsed)
                expanded.append(Double(route.expandedStates))
                lengths.append(route.lengthMeters)
                let straight = GeoMath.haversineMeters(graph.coordinate(at: pair.0), graph.coordinate(at: pair.1))
                detours.append(route.lengthMeters / straight)
            case .failure(.unreachable):
                unreachable += 1
                times.append(elapsed)
                unreachableTimes.append(elapsed)
            default:
                otherFailures += 1
            }
        }
        let totalMs = Double(now() - totalStart) / 1e6
        times.sort(); successTimes.sort(); unreachableTimes.sort(); expanded.sort(); lengths.sort(); detours.sort()
        payload[profile.kind.rawValue] = [
            "routes": lengths.count, "unreachable": unreachable, "otherFailures": otherFailures,
            "totalMilliseconds": totalMs,
            "medianMilliseconds": percentile(times, 0.5), "p95Milliseconds": percentile(times, 0.95),
            "p99Milliseconds": percentile(times, 0.99), "maxMilliseconds": times.last ?? 0,
            "meanMilliseconds": times.reduce(0, +) / Double(max(1, times.count)),
            "routesOnlyMedianMilliseconds": percentile(successTimes, 0.5),
            "routesOnlyP95Milliseconds": percentile(successTimes, 0.95),
            "routesOnlyMaxMilliseconds": successTimes.last ?? 0,
            "unreachableFastUnder1ms": unreachableTimes.filter { $0 < 1 }.count,
            "unreachableMedianMilliseconds": percentile(unreachableTimes, 0.5),
            "medianExpandedStates": percentile(expanded, 0.5), "p95ExpandedStates": percentile(expanded, 0.95),
            "medianRouteMeters": percentile(lengths, 0.5), "medianDetourFactor": percentile(detours, 0.5),
            "microsecondsPerExpandedState": (successTimes.reduce(0, +) * 1000) / max(1, expanded.reduce(0, +)),
        ] as [String: Any]
    }
    print(String(data: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted]),
                 encoding: .utf8)!)
} else if mode == "svg" {
    let prefix = args[4]
    let count = args.count > 5 ? Int(args[5])! : 3
    let minM = args.count > 6 ? Double(args[6])! : 1_500
    let maxM = args.count > 7 ? Double(args[7])! : 4_000
    var rng = SplitMix64(state: args.count > 8 ? UInt64(args[8])! : 7)
    let workspace = router.makeWorkspace()
    var written = 0
    while written < count {
        guard let (start, target) = randomPair(graph: graph, range: minM...maxM, rng: &rng),
              let foot = router.route(from: start, to: target, profile: .foot, workspace: workspace) else { continue }
        let bike = router.route(from: start, to: target, profile: .bicycle, workspace: workspace)
        let all = foot.points + (bike?.points ?? [])
        let margin = 0.003
        let minLat = all.map(\.latitude).min()! - margin, maxLat = all.map(\.latitude).max()! + margin
        let minLon = all.map(\.longitude).min()! - margin, maxLon = all.map(\.longitude).max()! + margin
        let kx = cos((minLat + maxLat) / 2 * .pi / 180)
        let width = 900.0
        let height = width * (maxLat - minLat) / ((maxLon - minLon) * kx)
        func xy(_ p: GeoPoint) -> String {
            String(format: "%.1f,%.1f", (p.longitude - minLon) / (maxLon - minLon) * width,
                   (maxLat - p.latitude) / (maxLat - minLat) * height)
        }
        func inside(_ p: GeoPoint) -> Bool {
            p.latitude >= minLat && p.latitude <= maxLat && p.longitude >= minLon && p.longitude <= maxLon
        }
        var svg = String(format: "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%.0f\" height=\"%.0f\" viewBox=\"0 0 %.0f %.0f\">\n",
                         width, height + 70, width, height + 70)
        svg += "<rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n<g stroke=\"#c8c8c8\" stroke-width=\"0.8\" fill=\"none\">\n"
        for edgeID in 0..<graph.edgeCount {
            let edge = graph.edge(at: edgeID)
            let a = graph.coordinate(at: edge.nodeA), b = graph.coordinate(at: edge.nodeB)
            guard inside(a) || inside(b) else { continue }
            let pts = graph.geometry(forEdge: edgeID)
            let color = edge.hasSteps ? " stroke=\"#9a6fb0\"" : (edge.highwayClass == .cycleway ? " stroke=\"#8fb8de\"" : "")
            svg += "<polyline\(color) points=\"\(pts.map(xy).joined(separator: " "))\"/>\n"
        }
        svg += "</g>\n"
        if let bike {
            svg += "<polyline fill=\"none\" stroke=\"#1f6fd1\" stroke-width=\"3.5\" stroke-opacity=\"0.8\" points=\"\(bike.points.map(xy).joined(separator: " "))\"/>\n"
        }
        svg += "<polyline fill=\"none\" stroke=\"#4a4f55\" stroke-width=\"3\" stroke-dasharray=\"7 4\" points=\"\(foot.points.map(xy).joined(separator: " "))\"/>\n"
        let s = xy(graph.coordinate(at: start)).split(separator: ","), t = xy(graph.coordinate(at: target)).split(separator: ",")
        svg += "<circle cx=\"\(s[0])\" cy=\"\(s[1])\" r=\"6\" fill=\"#2e9e44\"/><circle cx=\"\(t[0])\" cy=\"\(t[1])\" r=\"6\" fill=\"#c0262d\"/>\n"
        let bikeText = bike.map { String(format: "bisiklet %.2f km, maliyet %.0f", $0.lengthMeters / 1000, $0.cost) } ?? "bisiklet: rota yok"
        svg += String(format: "<text x=\"10\" y=\"%.0f\" font-family=\"Helvetica\" font-size=\"15\">%@ — düğüm %d → %d (yeşil → kırmızı)</text>\n",
                      height + 25, code, start, target)
        svg += String(format: "<text x=\"10\" y=\"%.0f\" font-family=\"Helvetica\" font-size=\"14\"><tspan fill=\"#4a4f55\">yaya %.2f km, maliyet %.0f</tspan>  <tspan fill=\"#1f6fd1\">%@</tspan>  (gri: graf, mor: merdiven, açık mavi: cycleway)</text>\n",
                      height + 50, foot.lengthMeters / 1000, foot.cost, bikeText)
        svg += "</svg>\n"
        written += 1
        let path = "\(prefix)-\(written).svg"
        try svg.write(toFile: path, atomically: true, encoding: .utf8)
        print("wrote \(path): foot \(Int(foot.lengthMeters)) m, bicycle \(bike.map { String(Int($0.lengthMeters)) } ?? "-") m")
    }
}
