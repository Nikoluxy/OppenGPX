import Foundation

// Standalone Swift harness for the OGPX core (incl. the boundary section), the router and the shape matcher.
// Compile together with OppenGPX/Core/**/*.swift and run with the routing
// directory as the first argument. Every province in the manifest is tested.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(("FAIL: " + message + "\n").data(using: .utf8)!)
    exit(1)
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fail(message)
    }
}

// Usage: ogpx-tests [--quick] [routing-dir] [app-bundle]
//   --bundle-only <app>: only the bundle test (pack boundary + a match from a built .app, no Tools/data)
//   --ui-only: only the UI state layer tests (OppenGPX/State and the app feature tests)
//   --quick: core correctness on a few small provinces (under 30 s); default: the full suite
//   (all 81 provinces, exhaustive component checks, matcher self-checks).
let isQuick = CommandLine.arguments.contains("--quick")
let positionalArguments = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
let quickProvinceCodes: Set<String> = ["TR-39", "TR-12", "TR-77"]
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let routingDirectory = positionalArguments.count > 0
    ? URL(fileURLWithPath: positionalArguments[0])
    : root.appendingPathComponent("OppenGPX/Resources/Routing")

if CommandLine.arguments.contains("--bundle-only") {
    // positional[0] is the built .app; no Tools/data and no source-tree routing directory is used.
    print("Suite: BUNDLE-ONLY")
    print("App bundle: \(positionalArguments.first ?? "(missing)")")
    try await runBundleTest(URL(fileURLWithPath: positionalArguments[0]), compareWith: nil)
    print("BUNDLE TEST PASSED")
    exit(0)
}

print(isQuick ? "Suite: QUICK" : "Suite: FULL")
print("Routing directory: \(routingDirectory.path)")

// MARK: - Manifest

let store = BundledProvincePackStore(directory: routingDirectory)
let provinces = try store.availableProvinces()
expect(provinces.count >= 1, "manifest should contain at least one province")
guard let kirklareli = provinces.first(where: { $0.code == "TR-39" }) else {
    fail("TR-39 missing from manifest")
}
expect(kirklareli.plate == 39, "TR-39 plate should be 39")
expect(kirklareli.nameTr == "Kırklareli", "Turkish name mismatch")
expect(kirklareli.nameEn == "Kirklareli", "English name mismatch")
expect(kirklareli.bbox.count == 4, "bbox must have four values")
print("PASS manifest: \(provinces.count) province(s), TR-39 \(kirklareli.file)")

// --ui-only: just the UI state layer tests (fast iteration while working on OppenGPX/State).
if CommandLine.arguments.contains("--ui-only") {
    try await runUIStateTests(store: store, provinces: provinces, routingDirectory: routingDirectory, quick: true)
    try await runAppFeatureTests(store: store, provinces: provinces, routingDirectory: routingDirectory)
    print("UI STATE TESTS PASSED")
    exit(0)
}

// MARK: - Reject bad magic / version / province / SHA-256

let packURL = routingDirectory.appendingPathComponent(kirklareli.file)
let original = try Data(contentsOf: packURL, options: [.mappedIfSafe])

func rejected(_ data: Data, expectedProvince: UInt16?, label: String) {
    do {
        _ = try RoutingGraph.load(data: data, expectedProvinceCode: expectedProvince)
        fail("\(label) was accepted but should have been rejected")
    } catch {
        print("PASS reject \(label): \(error)")
    }
}

var badMagic = original
badMagic[0] = 0x58 // 'X'
rejected(badMagic, expectedProvince: 39, label: "bad magic")

var badVersion = original
badVersion.withUnsafeMutableBytes { raw in
    raw.storeBytes(of: UInt16(999).littleEndian, toByteOffset: 4, as: UInt16.self)
}
rejected(badVersion, expectedProvince: 39, label: "bad version")

var badProvince = original
badProvince.withUnsafeMutableBytes { raw in
    raw.storeBytes(of: UInt16(34).littleEndian, toByteOffset: 8, as: UInt16.self)
}
rejected(badProvince, expectedProvince: 39, label: "wrong province code")

var badFlags = original
badFlags.withUnsafeMutableBytes { raw in
    raw.storeBytes(of: UInt16(0).littleEndian, toByteOffset: 10, as: UInt16.self)
}
rejected(badFlags, expectedProvince: 39, label: "missing required header flags")

// SHA-256 rejection is enforced by the store, not RoutingGraph. Write a
// tampered copy next to a manifest that still carries the original hash.
let tamperedDirectory = FileManager.default.temporaryDirectory
    .appendingPathComponent("ogpx-tamper-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: tamperedDirectory, withIntermediateDirectories: true)
var tampered = original
tampered[tampered.count - 1] ^= 0xFF
try tampered.write(to: tamperedDirectory.appendingPathComponent(kirklareli.file))
let manifestData = try Data(contentsOf: routingDirectory.appendingPathComponent("provinces.json"))
try manifestData.write(to: tamperedDirectory.appendingPathComponent("provinces.json"))
let tamperedStore = BundledProvincePackStore(directory: tamperedDirectory)
do {
    _ = try tamperedStore.loadGraph(for: "TR-39")
    fail("tampered SHA-256 was accepted")
} catch {
    print("PASS reject bad SHA-256: \(error)")
}
try? FileManager.default.removeItem(at: tamperedDirectory)

// MARK: - Per-province load, records, components, nearest node

func approximatelyEqual(_ a: Double, _ b: Double, tolerance: Double = 1e-6) -> Bool {
    abs(a - b) <= tolerance
}

var generator = SystemRandomNumberGenerator()

for entry in provinces where !isQuick || quickProvinceCodes.contains(entry.code) {
    print("--- \(entry.code) \(entry.nameTr) ---")
    let loadStart = DispatchTime.now().uptimeNanoseconds
    let graph = try store.loadGraph(for: entry.code)
    let loadNanoseconds = DispatchTime.now().uptimeNanoseconds - loadStart
    let loadMilliseconds = Double(loadNanoseconds) / 1_000_000.0
    print(String(format: "PASS load: %.2f ms (mmap + SHA-256 + header validation)", loadMilliseconds))

    expect(graph.header.provinceCode == UInt16(entry.plate), "\(entry.code) province code mismatch")
    expect(graph.header.formatVersion == OGPXFormat.currentVersion, "\(entry.code) format version mismatch")
    expect((graph.header.flags & OGPXFormat.HeaderFlag.required) == OGPXFormat.HeaderFlag.required,
           "\(entry.code) missing required header flags")
    if let nodeCount = entry.nodeCount {
        expect(graph.nodeCount == nodeCount, "\(entry.code) node count does not match manifest")
    }
    if let edgeCount = entry.edgeCount {
        expect(graph.edgeCount == edgeCount, "\(entry.code) edge count does not match manifest")
    }
    if let componentCount = entry.componentCount {
        expect(componentCount >= 1, "\(entry.code) component count must be positive")
    }
    if let largest = entry.largestComponentId {
        expect(largest == 0, "\(entry.code) largest component must be 0")
    }
    expect(graph.nodeCount > 0 && graph.edgeCount > 0, "\(entry.code) graph is empty")
    print("PASS header: \(graph.nodeCount) nodes, \(graph.edgeCount) edges")

    // Sampled edge geometry round trip.
    var sampledEdges = 0
    var sampledVertices = 0
    let geometryStride = max(1, graph.edgeCount / 500)
    for edgeID in Swift.stride(from: 0, to: graph.edgeCount, by: geometryStride) {
        let edge = graph.edge(at: edgeID)
        expect(edge.nodeA >= 0 && edge.nodeA < graph.nodeCount, "\(entry.code) edge \(edgeID) nodeA out of range")
        expect(edge.nodeB >= 0 && edge.nodeB < graph.nodeCount, "\(entry.code) edge \(edgeID) nodeB out of range")
        expect(edge.geometryCount >= 0, "\(entry.code) edge \(edgeID) has a negative geometry count")
        let geometry = graph.geometry(forEdge: edgeID)
        expect(geometry.count == edge.geometryCount + 2,
               "\(entry.code) edge \(edgeID) geometry count mismatch")
        if edge.geometryCount == 0 {
            expect(edge.geometryOffset == 0, "\(entry.code) flat edge \(edgeID) has a geometry offset")
        }
        let a = graph.coordinate(at: edge.nodeA)
        let b = graph.coordinate(at: edge.nodeB)
        expect(approximatelyEqual(geometry.first!.latitude, a.latitude), "\(entry.code) edge \(edgeID) start latitude mismatch")
        expect(approximatelyEqual(geometry.first!.longitude, a.longitude), "\(entry.code) edge \(edgeID) start longitude mismatch")
        expect(approximatelyEqual(geometry.last!.latitude, b.latitude), "\(entry.code) edge \(edgeID) end latitude mismatch")
        expect(approximatelyEqual(geometry.last!.longitude, b.longitude), "\(entry.code) edge \(edgeID) end longitude mismatch")
        sampledEdges += 1
        sampledVertices += geometry.count
    }
    print("PASS round trip: \(sampledEdges) sampled edges / \(sampledVertices) vertices")

    // Full record walk: every node and edge must be readable and self-consistent.
    var footEdges = 0
    var bikeEdges = 0
    var onewayEdges = 0
    var stepsEdges = 0
    for nodeID in 0..<graph.nodeCount {
        let node = graph.node(at: nodeID)
        expect(node.firstAdjacency >= 0, "\(entry.code) node \(nodeID) has negative adjacency offset")
        expect(node.firstAdjacency + node.adjacencyCount <= graph.header.adjacencyCount,
               "\(entry.code) node \(nodeID) adjacency range out of bounds")
        expect(node.coordinate.latitude >= -90 && node.coordinate.latitude <= 90,
               "\(entry.code) node \(nodeID) latitude out of range")
        expect(node.coordinate.longitude >= -180 && node.coordinate.longitude <= 180,
               "\(entry.code) node \(nodeID) longitude out of range")
    }
    for edgeID in 0..<graph.edgeCount {
        let edge = graph.edge(at: edgeID)
        expect(edge.geometryOffset >= 0 && edge.geometryOffset <= graph.header.geometryByteCount,
               "\(entry.code) edge \(edgeID) geometry range out of bounds")
        expect(edge.lengthMeters >= 0, "\(entry.code) edge \(edgeID) negative length")
        expect(edge.flags & ~OGPXFormat.EdgeFlag.all == 0,
               "\(entry.code) edge \(edgeID) has unknown flag bits")
        expect(graph.edgeFlags(at: edgeID) == edge.flags, "\(entry.code) edge \(edgeID) flag accessor mismatch")
        expect(graph.edgeLength(at: edgeID) == edge.lengthMeters, "\(entry.code) edge \(edgeID) length accessor mismatch")
        if edge.allowsFoot { footEdges += 1 }
        if edge.allowsBicycle { bikeEdges += 1 }
        if edge.isOneway { onewayEdges += 1 }
        if edge.hasSteps {
            stepsEdges += 1
            expect(edge.allowsFoot, "\(entry.code) steps edge \(edgeID) is not foot accessible")
        }
    }
    expect(footEdges > 0, "\(entry.code) has no foot-accessible edges")
    expect(bikeEdges > 0, "\(entry.code) has no bicycle-accessible edges")
    print("PASS attributes: foot \(footEdges), bike \(bikeEdges), oneway \(onewayEdges), steps \(stepsEdges)")
    print("PASS full record walk: \(graph.nodeCount) nodes, \(graph.edgeCount) edges")

    // Components: stored IDs must describe real components and follow length order.
    var adjacency = [[Int]](repeating: [], count: graph.nodeCount)
    for edgeID in 0..<graph.edgeCount {
        let edge = graph.edge(at: edgeID)
        adjacency[edge.nodeA].append(edgeID)
        if edge.nodeB != edge.nodeA {
            adjacency[edge.nodeB].append(edgeID)
        }
    }
    var seen = [Bool](repeating: false, count: graph.nodeCount)
    var componentNodeCounts: [Int] = []
    var componentEdgeCounts: [Int] = []
    var componentLengths: [Double] = []
    for start in 0..<graph.nodeCount where !seen[start] {
        var stack = [start]
        seen[start] = true
        var edgeSet = Set<Int>()
        var nodeCount = 0
        while let node = stack.popLast() {
            nodeCount += 1
            for edgeID in adjacency[node] {
                edgeSet.insert(edgeID)
                let edge = graph.edge(at: edgeID)
                let other = edge.nodeA == node ? edge.nodeB : edge.nodeA
                if !seen[other] {
                    seen[other] = true
                    stack.append(other)
                }
            }
        }
        let length = edgeSet.reduce(0.0) { $0 + graph.edge(at: $1).lengthMeters }
        componentNodeCounts.append(nodeCount)
        componentEdgeCounts.append(edgeSet.count)
        componentLengths.append(length)
    }
    let componentCount = componentNodeCounts.count
    expect(componentCount >= 1, "\(entry.code) no components found")
    if let declared = entry.componentCount {
        expect(declared == componentCount, "\(entry.code) manifest component count \(declared) != graph \(componentCount)")
    }
    // Every node's stored component ID must match a real component. Build the
    // node -> component mapping by re-walking each component.
    var storedComponentOfNode = [UInt16](repeating: UInt16.max, count: graph.nodeCount)
    var seen2 = [Bool](repeating: false, count: graph.nodeCount)
    var componentEdgesByID: [UInt16: Int] = [:]
    for start in 0..<graph.nodeCount where !seen2[start] {
        let componentID = graph.node(at: start).componentID
        var stack = [start]
        seen2[start] = true
        var componentEdgeSet = Set<Int>()
        while let node = stack.popLast() {
            expect(graph.node(at: node).componentID == componentID,
                   "\(entry.code) node \(node) component ID inconsistent inside one component")
            storedComponentOfNode[node] = componentID
            for edgeID in adjacency[node] {
                componentEdgeSet.insert(edgeID)
                let edge = graph.edge(at: edgeID)
                let other = edge.nodeA == node ? edge.nodeB : edge.nodeA
                if !seen2[other] {
                    seen2[other] = true
                    stack.append(other)
                }
            }
        }
        componentEdgesByID[componentID] = componentEdgeSet.count
    }
    expect(!storedComponentOfNode.contains(UInt16.max), "\(entry.code) some nodes have no component")
    for component in componentEdgeCounts.dropFirst() {
        expect(component >= 20, "\(entry.code) component below 20 edges survived")
    }
    let totalEdges = componentEdgeCounts.reduce(0, +)
    let edgeCountsDescending = componentEdgeCounts.sorted(by: >)
    let largestShare = Double(edgeCountsDescending[0]) / Double(totalEdges)
    expect(componentEdgesByID[0] == edgeCountsDescending[0],
           "\(entry.code) component 0 is not the largest component")
    if entry.code == "TR-34" {
        // Istanbul is split by the Bosphorus: Europe + Asia.
        expect(largestShare > 0.5, "\(entry.code) largest component only \(largestShare * 100)% of edges")
        let topTwo = Double(edgeCountsDescending[0] + edgeCountsDescending[1]) / Double(totalEdges)
        expect(topTwo > 0.90, "\(entry.code) Europe+Asia only \(topTwo * 100)% of edges")
    }
    if let components = entry.components {
        expect(components.count == componentCount, "\(entry.code) manifest component summary mismatch")
        expect(components.reduce(0) { $0 + $1.nodes } == graph.nodeCount, "\(entry.code) component node sum mismatch")
        expect(components.reduce(0) { $0 + $1.edges } == graph.edgeCount, "\(entry.code) component edge sum mismatch")
    }
    print(String(format: "PASS components: %d kept, largest %.1f%% of edges",
                 componentCount, largestShare * 100))

    // Nearest-node grid query vs brute force.
    var mismatches = 0
    let bounds = graph.bounds
    let samples = graph.nodeCount < 200_000 ? 20 : 8
    for _ in 0..<samples {
        let latitude = Double.random(in: bounds.minLatitude...bounds.maxLatitude, using: &generator)
        let longitude = Double.random(in: bounds.minLongitude...bounds.maxLongitude, using: &generator)
        let point = GeoPoint(latitude: latitude, longitude: longitude)
        guard let gridResult = graph.nearestNode(to: point),
              let bruteResult = graph.bruteForceNearestNode(to: point) else {
            fail("\(entry.code) nearest node returned nil")
        }
        if gridResult.nodeID != bruteResult.nodeID &&
            abs(gridResult.distanceMeters - bruteResult.distanceMeters) > 0.05 {
            mismatches += 1
            print("  mismatch at \(latitude),\(longitude): grid \(gridResult) brute \(bruteResult)")
        }
    }
    expect(mismatches == 0, "\(entry.code) \(mismatches) nearest-node mismatches")
    print("PASS nearest node: grid index matches brute force on \(samples) random points")

    // Component-filtered queries.
    let lastComponent = UInt16(componentCount - 1)
    for component in Set([UInt16(0), lastComponent]) {
        for _ in 0..<3 {
            let latitude = Double.random(in: bounds.minLatitude...bounds.maxLatitude, using: &generator)
            let longitude = Double.random(in: bounds.minLongitude...bounds.maxLongitude, using: &generator)
            let point = GeoPoint(latitude: latitude, longitude: longitude)
            guard let filtered = graph.nearestNode(to: point, inComponent: component),
                  let reference = graph.bruteForceNearestNode(to: point, componentID: component) else {
                fail("\(entry.code) component-filtered nearest node returned nil")
            }
            expect(graph.node(at: filtered.nodeID).componentID == component,
                   "\(entry.code) filtered result outside component \(component)")
            expect(abs(filtered.distanceMeters - reference.distanceMeters) <= 0.05,
                   "\(entry.code) filtered nearest mismatch in component \(component)")
        }
    }
    let known = graph.coordinate(at: 0)
    guard let knownResult = graph.nearestNode(to: known) else {
        fail("\(entry.code) known-node query returned nil")
    }
    expect(knownResult.distanceMeters < 0.01, "\(entry.code) known node query distance \(knownResult.distanceMeters)")
    if let largestNode = (0..<graph.nodeCount).first(where: { graph.node(at: $0).componentID == 0 }) {
        let largestKnown = graph.coordinate(at: largestNode)
        guard let largestResult = graph.nearestNodeInLargestComponent(to: largestKnown) else {
            fail("\(entry.code) largest-component query returned nil")
        }
        expect(largestResult.distanceMeters < 0.01,
               "\(entry.code) largest-component known node query distance \(largestResult.distanceMeters)")
    }
    print("PASS nearest node: component-filtered and largest-component queries")

    // Distance limit, invalid input, and access-rule helpers.
    guard let limited = graph.nearestNode(to: known, maxDistanceMeters: 0.001) else {
        fail("\(entry.code) known node was not found within 1 mm")
    }
    expect(limited.distanceMeters <= 0.001, "\(entry.code) distance limit was not enforced")
    let shifted = GeoPoint(latitude: known.latitude + 1e-5, longitude: known.longitude + 1e-5)
    expect(graph.nearestNode(to: shifted, maxDistanceMeters: 1e-6) == nil,
           "\(entry.code) distance limit returned a node that is too far away")
    expect(graph.nearestNode(to: GeoPoint(latitude: .nan, longitude: known.longitude)) == nil,
           "\(entry.code) NaN latitude was accepted")
    expect(graph.nearestNode(to: GeoPoint(latitude: known.latitude, longitude: .infinity)) == nil,
           "\(entry.code) infinite longitude was accepted")

    let firstEdge = graph.edge(at: 0)
    if firstEdge.allowsFoot {
        expect(graph.canTraverse(edgeID: 0, from: firstEdge.nodeA, profile: .foot),
               "\(entry.code) foot traversal rejected on a foot edge")
    } else {
        expect(!graph.canTraverse(edgeID: 0, from: firstEdge.nodeA, profile: .foot),
               "\(entry.code) foot traversal accepted on a non-foot edge")
    }
    if firstEdge.allowsBicycle && !firstEdge.hasSteps {
        expect(graph.canTraverse(edgeID: 0, from: firstEdge.nodeA, profile: .bicycle),
               "\(entry.code) bicycle traversal rejected on a bicycle edge")
        if firstEdge.isOneway && !firstEdge.hasOnewayBicycleException {
            expect(!graph.canTraverse(edgeID: 0, from: firstEdge.nodeB, profile: .bicycle),
                   "\(entry.code) oneway was not enforced for bicycles")
        }
    }
    if let unrelated = (0..<graph.nodeCount).first(where: { $0 != firstEdge.nodeA && $0 != firstEdge.nodeB }) {
        expect(!graph.canTraverse(edgeID: 0, from: unrelated, profile: .foot),
               "\(entry.code) traversal accepted from an unrelated node")
    }
    print("PASS access: distance limit, invalid input, and canTraverse")

    // Format invariants: cell-ordered node IDs and length >= stored chord.
    for nodeID in 0..<graph.nodeCount {
        let cell = graph.gridCell(ofNode: nodeID)
        expect(graph.nodeRange(inCell: cell).contains(nodeID), "\(entry.code) node \(nodeID) outside its grid cell range")
    }
    var maxChordExcess = 0.0
    for edgeID in 0..<graph.edgeCount {
        let edge = graph.edge(at: edgeID)
        let chord = GeoMath.haversineMeters(graph.coordinate(at: edge.nodeA), graph.coordinate(at: edge.nodeB))
        maxChordExcess = max(maxChordExcess, chord - edge.lengthMeters)
        expect(edge.lengthMeters >= chord * (1 - 1e-9),
               "\(entry.code) edge \(edgeID) length \(edge.lengthMeters) < chord \(chord)")
    }
    print(String(format: "PASS format invariants: cell-ordered nodes, length >= chord (max excess %.3g m)", maxChordExcess))

    // Router smoke test on every province (continuity, containment, cost model).
    try runRouterSmokeTest(graph: graph, entry: entry, routingDirectory: routingDirectory)
}

try runRouterTests(store: store, provinces: provinces, routingDirectory: routingDirectory, quick: isQuick)
try runDisplayGeometryTests(store: store, provinces: provinces, quick: isQuick)
try runProfileComponentTests(store: store, quick: isQuick)
try runStrongComponentTests(store: store, quick: isQuick)
runShapeMatchingTests()
try runTextShapeTests(quick: isQuick)
try await runShapeMatcherTests(store: store, provinces: provinces, quick: isQuick)
try await runTextMatchTest(store: store)
try await runTextMatcherSettingsTests(store: store)
try await runUIStateTests(store: store, provinces: provinces, routingDirectory: routingDirectory, quick: isQuick)
try await runAppFeatureTests(store: store, provinces: provinces, routingDirectory: routingDirectory)

// Optional: verify that the default directory resolver finds the manifest
// inside a real built .app bundle (flattened resource layout), that the pack
// carries the province boundary and that the matcher works from the bundle alone.
if positionalArguments.count > 1 {
    try await runBundleTest(URL(fileURLWithPath: positionalArguments[1]), compareWith: store)
}

/// Loads TR-39 from a built .app and runs a shape match with the outline taken from the pack only
/// (never touches `Tools/data`). With `--bundle-only` this is the whole run, executed from any directory.
func runBundleTest(_ appBundleURL: URL, compareWith store: BundledProvincePackStore?) async throws {
    guard let appBundle = Bundle(url: appBundleURL) else {
        fail("cannot open app bundle at \(appBundleURL.path)")
    }
    let bundleStore = BundledProvincePackStore(bundle: appBundle)
    let bundleGraph = try bundleStore.loadGraph(for: "TR-39")
    if let store {
        let directGraph = try store.loadGraph(for: "TR-39")
        expect(bundleGraph.nodeCount == directGraph.nodeCount, "bundle graph node count mismatch")
        expect(bundleGraph.edgeCount == directGraph.edgeCount, "bundle graph edge count mismatch")
    }
    expect(bundleGraph.header.formatVersion == 6 && bundleGraph.hasBoundary && bundleGraph.hasDisplayGeometry && bundleGraph.hasDisplayLayer,
           "bundle pack must be the current format with a boundary and both display sections")
    let province = ShapeMatchProvince(graph: bundleGraph)
    expect(province.boundary != nil, "province boundary must come from the pack")
    let outcome = try await ShapeMatcher().match(shape: try ShapeTemplate.heart.normalizedShape(), province: province,
                                                 profile: .foot, size: try ShapeSizing())
    guard case .found = outcome.status else { fail("bundle match failed: \(outcome.status.summary)") }
    // The About screen's data and licence texts are inside the bundle (and identical to the project's copies when known).
    guard let bundledLegal = LegalTexts.bundled(bundle: appBundle), bundledLegal.odbl.contains("ODC Open Database License"),
          bundledLegal.gpl.contains("GNU GENERAL PUBLIC LICENSE"), bundledLegal.notice.contains("OpenStreetMap") else {
        fail("the app bundle must contain NOTICE.txt, GPL-3.0.txt and ODbL-1.0.txt")
    }
    guard let bundledInfo = DataVersionInfo.load(directory: bundleStore.directory), !bundledInfo.osmSnapshot.isEmpty else {
        fail("the app bundle must contain data-version.json next to the packs")
    }
    expect(bundledLegal.notice.contains("Data version: \(bundledInfo.dataVersion)"), "the bundled NOTICE names the bundled data version")
    let about = AboutInfo(bundle: appBundle, dataVersion: bundledInfo.dataVersion, info: bundledInfo)
    expect(about.appVersion != "?" && about.build != "?", "the bundle declares a version and build")
    print("PASS app bundle legal texts: NOTICE and ODbL inside the bundle, data version \(bundledInfo.dataVersion), OSM snapshot \(bundledInfo.osmSnapshot), app version \(about.appVersion) (\(about.build))")
    print("PASS app bundle: resolved '\(bundleStore.directory.lastPathComponent)', loaded \(bundleGraph.nodeCount) nodes, boundary from the pack, heart matched (\(outcome.status.summary), best \(Int(outcome.routes[0].score)))")
}

print("ALL SWIFT TESTS PASSED")
