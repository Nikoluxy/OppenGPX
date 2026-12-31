import CoreGraphics
import Foundation

/// The road network of a province at far zoom (100 m/px and coarser), rendered once into **8-bit alpha masks** (one byte per pixel; the map
/// tints them with the road ink colour) for the levels of 100/200/400 metres per pixel. Drawing 15,000+ stroked polylines per frame is the
/// expensive part of the far-out map (0.4 s per frame in the software rasteriser); one tinted image costs almost nothing. (Between 20 and
/// 100 m/px the map draws `RoadTiles` instead.)
///
/// Content: the **finest level that fits** (`maximumPixels` per side: 50 m, or 100 m for a province wider or taller than 153.6 km such as
/// Istanbul, Ankara and Konya) is stroked from the road index: major roads opaque and thick, secondary roads lighter, plus the coverage fill of
/// the lower tiers (thin, at the opacity of the lightest tier). Every coarser level is **derived from the next finer one** by 2x2 pooling with a
/// gain (`downsampled`), so a dense city stays dense and a rural area stays a light skeleton at 200 and 400 m/px, and rendering costs one
/// stroke pass instead of one per level (Istanbul 1.1 s for the 100 m level; stroking 100,000 sub-pixel polylines directly at 400 m took 7 s).
/// The 50 m level is only the stroking base of a small province: it is pooled into the 100 m level and then dropped (it would be used below
/// 100 m/px, where the tiles draw instead; stroking small provinces at 100 m directly makes rural views much sparser).
/// Memory: 1 byte per pixel, a quarter of an RGBA bitmap.
///
/// **Display scale:** a raster can be rendered with `pixelScale` pixels per point (2 on a Retina display): the level still names the size of a
/// point in metres (it selects the level and the stroking base), the bitmap has `pixelScale` times as many pixels per side (4x the bytes), and
/// stroke widths are `pixelScale` times as many pixels, so the raster looks the same but is sharp on a 2x display.
public final class RoadFarRaster: @unchecked Sendable {
    /// Pixel size of the levels in metres, finest first (the 50 m level only exists while rendering, see above). A level is shown from its own
    /// size up to the next level's size (2x).
    public static let levels: [Double] = [50, 100, 200, 400]
    /// The raster is used from this zoom on (`ProvinceMapScene.farRaster`); below it the tiles (20 up to 100 m/px) and the vector map are drawn.
    public static let minimumMetersPerPixel = 100.0
    public static let maximumPixels = 3_072
    /// Gain applied when two levels are pooled: a line that is 2.4 px wide at one level is 1.2 px at the next, and the mean over a
    /// 2x2 block alone would make it look faint.
    public static let poolingGain = 1.7
    /// A raster pixel counts as "ink" in the coverage measures from this alpha (of 255) up (not every faint anti-aliasing pixel).
    public static let inkThreshold: UInt8 = 40
    /// The highest resolution a province raster is rendered at (pixels per point); 3x displays (iOS) get 2x: 9x the bytes would be too much.
    public static let maximumPixelScale = 2

    /// The raster resolution for a display's backing scale: the next whole number (1.0 -> 1, 2.0 -> 2, 1.5 -> 2), at most `maximumPixelScale`.
    public static func pixelScale(forDisplayScale displayScale: Double) -> Int {
        guard displayScale.isFinite, displayScale > 1.000_001 else { return 1 }
        return min(Int(ceil(displayScale - 1e-6)), maximumPixelScale)
    }

    /// An 8-bit alpha mask (one byte per pixel).
    public let image: CGImage
    /// The map-plane rectangle the image covers.
    public let bounds: CGRect
    /// The level: metres per point (per image pixel at `pixelScale` 1).
    public let metersPerPixel: Double
    /// Image pixels per point (1, or 2 on a Retina display).
    public let pixelScale: Int

    init(image: CGImage, bounds: CGRect, metersPerPixel: Double, pixelScale: Int = 1) {
        self.image = image
        self.bounds = bounds
        self.metersPerPixel = metersPerPixel
        self.pixelScale = pixelScale
    }

    /// Map-plane metres per image pixel.
    public var pixelMeters: Double { metersPerPixel / Double(pixelScale) }

    /// Bytes of the image (8 bits per pixel).
    public var byteCount: Int { image.bytesPerRow * image.height }

    /// The nominal level at `metersPerPixel` (the largest level not coarser than the view), nil when the vector map is used. The
    /// level actually drawn also depends on which levels exist (`ProvinceMapScene.farRaster`).
    public static func level(forMetersPerPixel mpp: Double) -> Double? {
        guard mpp >= minimumMetersPerPixel else { return nil }
        return levels.last { $0 <= mpp } ?? levels.first
    }

    /// Strokes one level from the index. nil when the bitmap would exceed `maximumPixels` per side, or when the surrounding task was
    /// cancelled (checked at every cell). `tiers` and `includeFill` override the content, so that a test can
    /// render major roads only, as the control for its coverage measure. The index's polyline cache is bypassed: a whole-province plan has thousands of cells and
    /// would evict what the vector map on screen is using.
    /// `scale` is the number of pixels per point (see the type's documentation); `maximumPixels` limits the size in points, so the bitmap has up to
    /// `maximumPixels * scale` pixels per side.
    /// `checkpoint` is called with the number of cells stroked so far (a test seam: tests cancel the running task from it to prove that a render
    /// stopped midway returns nothing).
    public static func render(index: RoadMapIndex, bounds: CGRect, metersPerPixel level: Double, scale: Int = 1,
                              tiers override: [RoadTier]? = nil, includeFill: Bool = true, checkpoint: ((Int) -> Void)? = nil) -> RoadFarRaster? {
        let scale = max(scale, 1)
        let pointWidth = Int((Double(bounds.width) / level).rounded(.up)), pointHeight = Int((Double(bounds.height) / level).rounded(.up))
        let width = pointWidth * scale, height = pointHeight * scale
        guard pointWidth > 0, pointHeight > 0, pointWidth <= maximumPixels, pointHeight <= maximumPixels,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: nil,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue))
        else { return nil }
        // Every edge of the shown tiers (major + secondary) without a budget, plus the coverage fill of the lower tiers.
        let plan = index.plan(visible: bounds, metersPerPixel: CGFloat(level), budget: [Int.max, Int.max, Int.max, Int.max],
                              tiers: override ?? [.major, .secondary], fill: includeFill)
        context.setLineCap(.butt)
        context.setLineJoin(.bevel)
        context.setAllowsAntialiasing(true)
        func pixel(_ p: CGPoint) -> CGPoint {
            // Map plane (y south) -> bitmap rows (CoreGraphics y runs up, so the first row is the northern edge).
            CGPoint(x: (p.x - bounds.minX) / level * CGFloat(scale), y: CGFloat(height) - (p.y - bounds.minY) / level * CGFloat(scale))
        }
        // Fill first (at the opacity of the lightest tier, so it is at least 2:1 against the land), then secondary, then major on top.
        var cells = 0
        for pass in [(fill: true, tier: RoadTier.path), (false, .secondary), (false, .major)] {
            let (alpha, width): (CGFloat, CGFloat) = pass.fill ? (MapRoadStyle.opacity(of: .path), 1.1)
                : (MapRoadStyle.opacity(of: pass.tier), MapRoadStyle.lineWidth(of: pass.tier))
            context.setStrokeColor(CGColor(gray: 0, alpha: alpha))   // alpha-only context: the opacity is all that is kept
            context.setLineWidth(width * CGFloat(scale))
            for draw in plan.draws where draw.isFill == pass.fill && (pass.fill || draw.tier == pass.tier) {
                cells += 1
                checkpoint?(cells)
                if Task.isCancelled { return nil }   // cancelling the raster task stops the render at the next cell
                let set = index.polylines(for: draw, useCache: false)
                for polyline in 0..<set.polylineCount {
                    let start = Int(set.offsets[polyline]), end = Int(set.offsets[polyline + 1])
                    guard end - start >= 2 else { continue }
                    context.move(to: pixel(set.points[start]))
                    for point in set.points[(start + 1)..<end] { context.addLine(to: pixel(point)) }
                }
                context.strokePath()   // per cell: one huge path per pass made rendering 20x slower (62 s for Istanbul)
            }
        }
        guard let image = context.makeImage() else { return nil }
        // The bitmap is `width x height` pixels of `level` metres: it covers a slightly larger rectangle than `bounds`.
        let covered = CGRect(x: bounds.minX, y: bounds.minY, width: Double(pointWidth) * level, height: Double(pointHeight) * level)
        return RoadFarRaster(image: image, bounds: covered, metersPerPixel: level, pixelScale: scale)
    }

    /// The next coarser level (twice the pixel size): the alpha of each 2x2 block averaged and multiplied by `poolingGain`.
    public func downsampled() -> RoadFarRaster? {
        guard let data = image.dataProvider?.data, let source = CFDataGetBytePtr(data) else { return nil }
        let width = (image.width + 1) / 2, height = (image.height + 1) / 2
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: nil,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue)),
              let target = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let sourceRow = image.bytesPerRow, targetRow = context.bytesPerRow
        for y in 0..<height {
            for x in 0..<width {
                var sum = 0
                for dy in 0..<2 { for dx in 0..<2 {
                    let sx = 2 * x + dx, sy = 2 * y + dy
                    if sx < image.width, sy < image.height { sum += Int(source[sy * sourceRow + sx]) }
                } }
                target[y * targetRow + x] = UInt8(min(255.0, Double(sum) / 4 * Self.poolingGain))
            }
        }
        guard let pooled = context.makeImage() else { return nil }
        let level = metersPerPixel * 2
        let pixel = level / Double(pixelScale)
        return RoadFarRaster(image: pooled, bounds: CGRect(x: bounds.minX, y: bounds.minY, width: Double(width) * pixel, height: Double(height) * pixel),
                             metersPerPixel: level, pixelScale: pixelScale)
    }

    /// All levels from 100 m/px that fit, finest first: the finest level that fits is stroked, the coarser ones are pooled from it. Empty when
    /// cancelled or when no level fits.
    /// `checkpoint` is passed to `render` (test seam, see there).
    @concurrent
    public static func renderLevels(index: RoadMapIndex, bounds: CGRect, scale: Int = 1, checkpoint: (@Sendable (Int) -> Void)? = nil) async -> [RoadFarRaster] {
        var rasters: [RoadFarRaster] = []
        for level in levels {
            if Task.isCancelled { return [] }
            if let last = rasters.last {
                guard last.metersPerPixel * 2 == level, let pooled = last.downsampled() else { break }
                rasters.append(pooled)
            } else if let finest = render(index: index, bounds: bounds, metersPerPixel: level, scale: scale, checkpoint: checkpoint) {
                rasters.append(finest)
            }
        }
        // Levels finer than the zoom the rasters are used from are only the stroking base: not kept.
        return Task.isCancelled ? [] : rasters.filter { $0.metersPerPixel >= minimumMetersPerPixel }
    }

    /// The mean alpha (0...1) over the pixels in `rect` (map-plane metres), 0 when outside the raster: the visual density, independent of the pixel size.
    public func meanAlpha(in rect: CGRect) -> Double {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        let visible = rect.intersection(bounds)
        guard !visible.isNull else { return 0 }
        let pixel = pixelMeters
        let x0 = max(Int((Double(visible.minX) - Double(bounds.minX)) / pixel), 0)
        let x1 = min(Int(ceil((Double(visible.maxX) - Double(bounds.minX)) / pixel)) - 1, image.width - 1)
        let y0 = max(Int((Double(visible.minY) - Double(bounds.minY)) / pixel), 0)
        let y1 = min(Int(ceil((Double(visible.maxY) - Double(bounds.minY)) / pixel)) - 1, image.height - 1)
        guard x0 <= x1, y0 <= y1 else { return 0 }
        var sum = 0, total = 0
        for y in y0...y1 { for x in x0...x1 {
            total += 1
            sum += Int(bytes[y * image.bytesPerRow + x])
        } }
        return Double(sum) / Double(total) / 255
    }

    /// The share of the pixels in `rect` (map-plane metres) that are ink (alpha at least `inkThreshold`), 0 when outside the raster.
    public func inkShare(in rect: CGRect) -> Double {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        let visible = rect.intersection(bounds)
        guard !visible.isNull else { return 0 }
        let pixel = pixelMeters
        let x0 = max(Int((Double(visible.minX) - Double(bounds.minX)) / pixel), 0)
        let x1 = min(Int(ceil((Double(visible.maxX) - Double(bounds.minX)) / pixel)) - 1, image.width - 1)
        let y0 = max(Int((Double(visible.minY) - Double(bounds.minY)) / pixel), 0)
        let y1 = min(Int(ceil((Double(visible.maxY) - Double(bounds.minY)) / pixel)) - 1, image.height - 1)
        guard x0 <= x1, y0 <= y1 else { return 0 }
        var ink = 0, total = 0
        for y in y0...y1 { for x in x0...x1 {
            total += 1
            if bytes[y * image.bytesPerRow + x] >= Self.inkThreshold { ink += 1 }
        } }
        return Double(ink) / Double(total)
    }
}
