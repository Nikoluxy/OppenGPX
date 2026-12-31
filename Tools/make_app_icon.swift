// Renders the app icon into OppenGPX/Assets.xcassets/AppIcon.appiconset. Run from the project root:
//   swiftc -O Tools/make_app_icon.swift -o /tmp/ogpx-make-icon && /tmp/ogpx-make-icon
//
// The design sources are Tools/icon/oppengpx-icon.svg (64 px and larger) and Tools/icon/oppengpx-icon-small.svg (16 and 32 px, and
// their @2x). This file draws the same shapes with CoreGraphics: path data, colours, widths, caps and joins are copied from the SVGs,
// so a change to an SVG must be made here too. To check the port, render one design as the SVG shows it (whole 100x100 design space,
// no icon margin, no shadow) and compare it with an SVG renderer:
//   /tmp/ogpx-make-icon --plain large|small <pixels> <file.png>
import AppKit

// MARK: - Design (100x100 space, y down)

let heart = "M50 86 C40 76 22 63 18 51 C14 38 22 24 34 24 C42 24 48 30 50 36 C52 30 58 24 66 24 C78 24 86 38 82 51 C78 63 60 76 50 86 Z"
let mainRoads = "M-4 71 C14 64 26 71 38 62 C52 52 70 59 104 43 M23 -4 C19 14 9 27 -4 46 M77 -4 C80 19 92 33 104 37 M50 86 C44 92 38 97 33 104 M50 36 C54 24 61 13 73 -4 M69 104 C74 90 86 83 104 80"
let minorRoads = "M-4 23 C9 25 20 17 31 22 C38 25 45 30 50 36 M-4 93 C10 87 24 90 41.1 94.6 M82 51 C90 54 96 61 104 63 M18 51 C12 58 7 67 -4 75 M34 24 C36 14 33 7 38 -4 M38 62 C42 52 46 44 50 36 M68.3 69.3 C70 80 76 90 84 104 M93 57.4 C92 66 94 76 104 84 M58 -4 C60 6 64 14 66 24"
let river = "M60 -4 C66 6 76 9 84 12 C94 17 98 25 106 27"
let parkWest = "M6 76 C12 73 22 76 24 84 C26 92 16 98 8 96 C2 94 0 80 6 76 Z"
let parkEast = "M78 66 C84 64 90 68 89 74 C88 80 80 80 77 76 C75 72 75 68 78 66 Z"

/// The rounded square of the design: `<rect x="4" y="4" width="92" height="92" rx="22"/>`.
let designBody = CGRect(x: 4, y: 4, width: 92, height: 92)
let designRadius: CGFloat = 22

enum Design: String { case large, small }

/// The path of SVG path data that uses absolute M, C and Z commands only (all the sources use).
func path(_ data: String) -> CGPath {
    let path = CGMutablePath()
    var command: Character = "M"
    var numbers: [CGFloat] = []
    for token in data.split(separator: " ") {
        var text = token
        if let first = text.first, first.isLetter {
            precondition("MCZ".contains(first) && numbers.isEmpty, "unsupported path data: \(data)")
            command = first
            text = text.dropFirst()
            if command == "Z" { path.closeSubpath(); continue }
        }
        guard let number = Double(text) else { preconditionFailure("not a number: \(token)") }
        numbers.append(CGFloat(number))
        if command == "M", numbers.count == 2 {
            path.move(to: CGPoint(x: numbers[0], y: numbers[1]))
            numbers = []
        } else if command == "C", numbers.count == 6 {
            path.addCurve(to: CGPoint(x: numbers[4], y: numbers[5]), control1: CGPoint(x: numbers[0], y: numbers[1]),
                          control2: CGPoint(x: numbers[2], y: numbers[3]))
            numbers = []
        }
    }
    precondition(numbers.isEmpty, "incomplete path data: \(data)")
    return path
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, opacity: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: sRGB, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, opacity])!
}

func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Draws a design; the context's user space must be the design space (y down). Cap and join default to the SVG defaults.
func draw(_ design: Design, in context: CGContext) {
    func fill(_ data: String, _ hex: UInt32) {
        context.addPath(path(data))
        context.setFillColor(color(hex))
        context.fillPath()
    }
    func stroke(_ shape: CGPath, _ paint: CGColor, width: CGFloat, cap: CGLineCap = .butt, join: CGLineJoin = .miter) {
        context.addPath(shape)
        context.setStrokeColor(paint)
        context.setLineWidth(width)
        context.setLineCap(cap)
        context.setLineJoin(join)
        context.setMiterLimit(4)   // the SVG default
        context.strokePath()
    }

    context.saveGState()
    context.addPath(roundedRect(designBody, radius: designRadius))
    context.clip()
    context.setFillColor(color(0xEFEBE3))
    context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
    switch design {
    case .large:
        fill(parkWest, 0xCFE3C0)
        fill(parkEast, 0xCFE3C0)
        stroke(path(river), color(0xA9CBE8), width: 9, cap: .round)
        stroke(path(minorRoads), color(0xDCD6CA), width: 3.6, cap: .round)
        stroke(path(mainRoads), color(0xD3CCBE), width: 6.4, cap: .round)
        stroke(path(heart), color(0xD3CCBE), width: 6.4, join: .round)
        stroke(path(minorRoads), color(0xFFFFFF), width: 2.2, cap: .round)
        stroke(path(mainRoads), color(0xFFFFFF), width: 4.8, cap: .round)
        stroke(path(heart), color(0xFFFFFF), width: 9.5, join: .round)
        stroke(path(heart), color(0x0A7CFF), width: 5.6, join: .round)
        let marker = CGPath(ellipseIn: CGRect(x: 50 - 5.2, y: 86 - 5.2, width: 10.4, height: 10.4), transform: nil)
        context.addPath(marker)
        context.setFillColor(color(0xFFFFFF))
        context.fillPath()
        stroke(marker, color(0x0A7CFF), width: 2.8)
    case .small:
        stroke(path(river), color(0xA9CBE8), width: 11, cap: .round)
        stroke(path(mainRoads), color(0xFFFFFF), width: 6, cap: .round)
        stroke(path(heart), color(0xFFFFFF), width: 13, join: .round)
        stroke(path(heart), color(0x0A7CFF), width: 8.5, join: .round)
    }
    context.restoreGState()

    let border = roundedRect(CGRect(x: 4.5, y: 4.5, width: 91, height: 91), radius: 22)
    switch design {
    case .large: stroke(border, color(0x000000, opacity: 0.12), width: 1)
    case .small: stroke(border, color(0x000000, opacity: 0.15), width: 2)
    }
}

// MARK: - Rendering

/// A square PNG; `body` draws with the origin at the bottom left, one unit per pixel.
func png(pixels: Int, body: (CGContext, CGFloat) -> Void) -> Data {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    body(context, CGFloat(pixels))
    return withoutMetadata(NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!)
}

/// The PNG with only the chunks that define the pixels and their colour: the encoder adds an EXIF block that nothing needs.
func withoutMetadata(_ png: Data) -> Data {
    var result = png.prefix(8), index = 8
    while index < png.count {
        let length = png[index..<index + 4].reduce(0) { $0 << 8 | Int($1) }
        let chunk = png[index..<index + 12 + length]   // length, type, data, CRC
        if ["IHDR", "sRGB", "IDAT", "IEND"].contains(String(decoding: chunk.dropFirst(4).prefix(4), as: UTF8.self)) { result += chunk }
        index += chunk.count
    }
    return result
}

/// The icon: the design's rounded square is the icon body of the macOS template (824 of 1024, centred), with its drop shadow.
func icon(_ design: Design, pixels: Int) -> Data {
    png(pixels: pixels) { context, size in
        let body = CGRect(x: size * 100 / 1024, y: size * 100 / 1024, width: size * 824 / 1024, height: size * 824 / 1024)
        context.setShadow(offset: CGSize(width: 0, height: -size * 0.01), blur: size * 0.025, color: color(0x000000, opacity: 0.28))
        context.beginTransparencyLayer(auxiliaryInfo: nil)   // one shadow for the whole artwork
        let scale = body.width / designBody.width
        context.translateBy(x: body.minX, y: body.maxY)
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -designBody.minX, y: -designBody.minY)
        draw(design, in: context)
        context.endTransparencyLayer()
    }
}

/// The design as an SVG renderer shows it: the whole design space, no shadow.
func plain(_ design: Design, pixels: Int) -> Data {
    png(pixels: pixels) { context, size in
        context.translateBy(x: 0, y: size)
        context.scaleBy(x: size / 100, y: -size / 100)
        draw(design, in: context)
    }
}

let arguments = CommandLine.arguments
if arguments.count > 1 {
    guard arguments.count == 5, arguments[1] == "--plain", let design = Design(rawValue: arguments[2]), let pixels = Int(arguments[3]), pixels > 0 else {
        print("usage: \(arguments[0]) [--plain large|small <pixels> <file.png>]")
        exit(2)
    }
    try! plain(design, pixels: pixels).write(to: URL(fileURLWithPath: arguments[4]))
    exit(0)
}

let outputDirectory = "OppenGPX/Assets.xcassets/AppIcon.appiconset"
try? FileManager.default.createDirectory(atPath: outputDirectory, withIntermediateDirectories: true)
var images: [String] = []
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try! icon(points <= 32 ? .small : .large, pixels: points * scale).write(to: URL(fileURLWithPath: "\(outputDirectory)/\(name)"))
    images.append("""
        { "filename" : "\(name)", "idiom" : "mac", "scale" : "\(scale)x", "size" : "\(points)x\(points)" }
    """)
}
let contents = "{\n  \"images\" : [\n" + images.joined(separator: ",\n") + "\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n"
try! contents.write(toFile: "\(outputDirectory)/Contents.json", atomically: true, encoding: .utf8)
print("wrote \(images.count) icon images to \(outputDirectory)")
