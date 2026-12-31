import Foundation

// Preview of text mode: renders the font table and the test words to SVG and prints the path metrics as Markdown
// tables. No app UI is involved.
//
//   swiftc -O -swift-version 6 -warnings-as-errors OppenGPX/Core/Routing/*.swift OppenGPX/Core/Geometry/*.swift \
//       OppenGPX/Core/ShapeMatching/*.swift OppenGPX/Core/TextShape/*.swift Tools/tests/swift/textpreview/main.swift \
//       -o /tmp/ogpx-textpreview && /tmp/ogpx-textpreview /tmp/ogpx-textpreview-out

let arguments = CommandLine.arguments
let outputDirectory = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : "/tmp/ogpx-textpreview-out")
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

let testWords = [("ANKARA", "ankara"), ("IZMIR", "izmir"), ("ÇAĞLA", "cagla"), ("İSTANBUL", "istanbul"),
                 ("ÖZGÜR", "ozgur"), ("2026", "2026"), ("ALİ VELİ", "ali-veli")]

func number(_ value: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", value) }

struct SVG {
    var body = ""
    mutating func line(_ a: (Double, Double), _ b: (Double, Double), color: String, width: Double, dash: String? = nil) {
        let dashed = dash.map { " stroke-dasharray=\"\($0)\"" } ?? ""
        body += "<line x1=\"\(number(a.0))\" y1=\"\(number(a.1))\" x2=\"\(number(b.0))\" y2=\"\(number(b.1))\" "
            + "stroke=\"\(color)\" stroke-width=\"\(width)\" stroke-linecap=\"round\"\(dashed)/>\n"
    }
    mutating func text(_ value: String, _ x: Double, _ y: Double, size: Double, color: String = "#333", anchor: String = "start") {
        body += "<text x=\"\(number(x))\" y=\"\(number(y))\" font-size=\"\(size)\" fill=\"\(color)\" text-anchor=\"\(anchor)\">\(value)</text>\n"
    }
    func document(width: Double, height: Double) -> String {
        "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(Int(width))\" height=\"\(Int(height))\" "
            + "font-family=\"Helvetica, Arial, sans-serif\">\n<rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n"
            + body + "</svg>\n"
    }
}

// MARK: - Font table

/// One table of all glyphs starting at `top`; returns its height.
func fontSection(_ svg: inout SVG, top: Double, title: String) -> Double {
    let columns = 7, unit = 16.0, cellWidth = 120.0, cellHeight = 200.0, header = 56.0
    let characters = StrokeFont.supportedCharacters
    let rows = (characters.count + columns - 1) / columns
    svg.text(title, 12, top + 24, size: 18)
    svg.text("black: strokes · red dashed: links · grid: 1 unit · blue: baseline (y 0) and cap height (y 6)",
             12, top + 44, size: 12, color: "#666")
    for (index, character) in characters.enumerated() {
        let glyph = StrokeFont.glyph(for: character)!
        let ink = "#111"
        let ox = Double(index % columns) * cellWidth, oy = top + header + Double(index / columns) * cellHeight
        let left = ox + (cellWidth - glyph.width * unit) / 2
        let baseline = oy + 8 + StrokeFont.maximumY * unit
        func map(_ p: FontPoint) -> (Double, Double) { (left + p.x * unit, baseline - p.y * unit) }
        for y in Int(StrokeFont.minimumY)...Int(StrokeFont.maximumY) {
            let guide = y == 0 || y == 6
            svg.line(map(FontPoint(0, Double(y))), map(FontPoint(glyph.width, Double(y))), color: guide ? "#9bb8e0" : "#e8e8e8", width: 1)
        }
        for x in 0...Int(glyph.width) {
            svg.line(map(FontPoint(Double(x), StrokeFont.minimumY)), map(FontPoint(Double(x), StrokeFont.maximumY)),
                     color: "#e8e8e8", width: 1)
        }
        for stroke in glyph.strokes {
            for position in 1..<stroke.count { svg.line(map(stroke[position - 1]), map(stroke[position]), color: ink, width: 3.5) }
        }
        for link in glyph.links { svg.line(map(link.from), map(link.to), color: "#d62728", width: 2.5, dash: "4,3") }
        let code = character.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
        svg.text("\(character)  \(code)", ox + cellWidth / 2, oy + cellHeight - 14, size: 12, anchor: "middle")
    }
    return header + Double(rows) * cellHeight
}

/// font.svg: the whole font.
func fontTable() -> String {
    var svg = SVG()
    let columns = 7, cellWidth = 120.0
    let height = fontSection(&svg, top: 0,
                             title: "ÖppenGPX single-stroke font (\(StrokeFont.supportedCharacters.count) glyphs)")
    return svg.document(width: Double(columns) * cellWidth, height: height)
}

// MARK: - Word previews

func wordPreview(_ shape: TextShape) -> String {
    let path = shape.path
    let unit = 22.0, margin = 30.0, header = 78.0
    let xs = path.segments.flatMap { [$0.from.x, $0.to.x] }, ys = path.segments.flatMap { [$0.from.y, $0.to.y] }
    let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
    let width = max((maxX - minX) * unit + 2 * margin, 620), height = (maxY - minY) * unit + 2 * margin + header
    func map(_ p: FontPoint) -> (Double, Double) {
        (margin + (p.x - minX) * unit, header + margin + (maxY - p.y) * unit)
    }
    var svg = SVG()
    svg.text("\(path.text) — path \(number(path.totalLength)) units: strokes \(number(path.strokeLength)), "
             + "retraced \(number(path.retraceLength)), connectors \(number(path.connectorLength)) "
             + "(visible \(number(path.visibleConnectorLength)))", 12, 22, size: 13)
    svg.text("black: stroke · grey (offset): retrace · red dashed: connector · green circle: start · blue square: end · "
             + "numbers: order of the segments", 12, 40, size: 11, color: "#666")
    svg.text("minimum route \(number(shape.minimumRouteKm, 2)) km at \(Int(TextShape.minimumLetterHeightMeters)) m letters",
             12, 58, size: 11, color: "#666")
    for segment in path.segments where segment.kind == .stroke {
        svg.line(map(segment.from), map(segment.to), color: "#111", width: 5)
    }
    for segment in path.segments where segment.kind == .retrace {
        // Offset to the side so a retrace stays visible next to its stroke.
        let a = map(segment.from), b = map(segment.to)
        let length = max(((b.0 - a.0) * (b.0 - a.0) + (b.1 - a.1) * (b.1 - a.1)).squareRoot(), 1)
        let dx = -(b.1 - a.1) / length * 4.5, dy = (b.0 - a.0) / length * 4.5
        svg.line((a.0 + dx, a.1 + dy), (b.0 + dx, b.1 + dy), color: "#7F7F7F", width: 2.5)
    }
    for segment in path.segments where segment.kind == .connector {
        svg.line(map(segment.from), map(segment.to), color: "#d62728", width: 2.5, dash: "5,4")
    }
    for (index, segment) in path.segments.enumerated() {
        // Arrow head and order number near the first third of the segment.
        let a = map(segment.from), b = map(segment.to)
        let length = ((b.0 - a.0) * (b.0 - a.0) + (b.1 - a.1) * (b.1 - a.1)).squareRoot()
        guard length > 0 else { continue }
        let ux = (b.0 - a.0) / length, uy = (b.1 - a.1) / length
        let side = segment.isRepeat ? 11.0 : -11.0
        let tip = (a.0 + ux * length * 0.6, a.1 + uy * length * 0.6)
        if !segment.isRepeat {
            svg.line((tip.0 - ux * 6 - uy * 4, tip.1 - uy * 6 + ux * 4), tip, color: "#2b6", width: 1.5)
            svg.line((tip.0 - ux * 6 + uy * 4, tip.1 - uy * 6 - ux * 4), tip, color: "#2b6", width: 1.5)
        }
        svg.text("\(index + 1)", a.0 + ux * length * 0.4 - uy * side, a.1 + uy * length * 0.4 + ux * side + 3, size: 8,
                 color: segment.isRepeat ? "#c34500" : "#777", anchor: "middle")
    }
    let start = map(path.start), end = map(path.end)
    svg.body += "<circle cx=\"\(number(start.0))\" cy=\"\(number(start.1))\" r=\"7\" fill=\"#2ca02c\"/>\n"
    svg.body += "<rect x=\"\(number(end.0 - 5))\" y=\"\(number(end.1 - 5))\" width=\"10\" height=\"10\" fill=\"#1f77b4\"/>\n"
    return svg.document(width: width, height: height)
}

try fontTable().write(to: outputDirectory.appendingPathComponent("font.svg"), atomically: true, encoding: .utf8)
print("| Text | Path (units) | Strokes | Retraced | Connectors (travelled) | Visible connectors | Start (x, y) | End (x, y) |")
print("|---|---:|---:|---:|---:|---:|---|---|")
var shapes: [TextShape] = []
for (word, file) in testWords {
    let shape = try TextShape(word)
    shapes.append(shape)
    try wordPreview(shape).write(to: outputDirectory.appendingPathComponent("word-\(file).svg"), atomically: true, encoding: .utf8)
    let path = shape.path
    print("| \(path.text) | \(number(path.totalLength)) | \(number(path.strokeLength)) | \(number(path.retraceLength)) | "
          + "\(number(path.connectorLength)) | \(number(path.visibleConnectorLength)) | "
          + "(\(number(path.start.x)), \(number(path.start.y))) | (\(number(path.end.x)), \(number(path.end.y))) |")
}

print("\n| Text | Letter height at 5 km (m) | Minimum route (km) at \(Int(TextShape.minimumLetterHeightMeters)) m | Width at minimum (km) | "
      + "Letter height at 30 km (m) | Shape samples | Waypoint-relevant: jumps / turn-rounds |")
print("|---|---:|---:|---:|---:|---:|---|")
for shape in shapes {
    let minimum = try shape.size(.routeLength(km: shape.minimumRouteKm))
    print("| \(shape.path.text) | \(number(shape.letterHeightMeters(totalKm: 5), 0)) | \(number(shape.minimumRouteKm, 2)) | "
          + "\(number(minimum.widthMeters / 1_000, 2)) | \(number(shape.letterHeightMeters(totalKm: 30), 0)) | \(shape.shape.points.count) | "
          + "\(shape.shape.jumpSegments.count) / \(shape.shape.turnaroundSamples.count) |")
}

// Per character: the walk of the character on its own (path length decides what fits).
print("\n| Character | Path (units) | Retraced | Visible connectors |")
print("|---|---:|---:|---:|")
for character in StrokeFont.supportedCharacters {
    let path = try TextPathBuilder.path(for: String(character))
    print("| \(character) | \(number(path.totalLength)) | \(number(path.retraceLength)) | \(number(path.visibleConnectorLength)) |")
}

// What fits: the longest path that stays within 30 km at the minimum letter height.
let limitUnits = ShapeSizing.allowedRangeKm.upperBound * 1_000 / TextShape.minimumLetterHeightMeters * StrokeFont.capHeight
print("\nLongest path within the limit: \(number(limitUnits, 0)) units.")
for word in ["WWWWWWWWWW", "MMMMMMMMMM", "8888888888", "BBBBBBBBBB", "ÖÖÖÖÖÖÖÖÖÖ", "ĞĞĞĞĞĞĞĞĞĞ", "İSTANBUL34", "KIRKLARELİ",
             "GÜMÜŞHANE", "ABCDEFGHIJ", "0123456789"] {
    let shape = try TextShape(word)
    print("- \(shape.path.text): \(number(shape.path.totalLength)) units, minimum \(number(shape.minimumRouteKm, 2)) km, "
          + (shape.fitsLengthLimit ? "fits" : "does NOT fit"))
}

print("\nBuild time per word (debug preview, this run):")
for (word, _) in testWords + [("ÖÖÖÖÖÖÖÖÖÖ", "")] {
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<20 { _ = try TextShape(word) }
    print("- \(word): \(number(Double(DispatchTime.now().uptimeNanoseconds - start) / 20 / 1e6, 2)) ms")
}
