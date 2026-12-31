import CoreGraphics
import Foundation

/// How the road layer of the schematic map looks, in one place that the vector map, the tiles, the far-zoom rasters and the tests share.
///
/// A road is the appearance's **ink** colour at a per-tier **opacity** (`opacity(of:)`): major roads opaque, lower tiers lighter. That is
/// what lets the raster layers be 8-bit alpha masks tinted with one colour (an RGBA bitmap per tile would cost four times the memory),
/// and it makes a raster tile look exactly like the vector strokes of the same tier. The colour a tier shows on the land is the ink
/// blended over `land` (`composite`); `contrast` is the WCAG 2 contrast ratio of that colour against the land. The values below give
/// (measured by `MapRoadStyle.contrastTable`, asserted by the tests):
///
///     light (ink 6B7780 on white)      major 4.59  secondary 3.47  minor 2.76  path 2.33
///     dark  (ink A9B1B8 on 34373B)     major 5.51  secondary 4.45  minor 3.65  path 3.12
///
/// The lowest tiers (service roads, tracks, footways: also what the coverage fill draws) are at least 2:1 against the land in both
/// appearances, so that areas with only such roads stay visible on the map.
public enum MapRoadStyle {
    public struct Appearance: Sendable {
        /// The map land colour the roads are drawn on (0xRRGGBB).
        public let land: UInt32
        /// The road ink colour at full opacity.
        public let ink: UInt32
        /// The casing on both sides of the selected route, which separates it from the roads it crosses and follows.
        public let casing: UInt32
    }

    public static let light = Appearance(land: 0xFFFFFF, ink: 0x6B7780, casing: 0xFFFFFF)
    public static let dark = Appearance(land: 0x34373B, ink: 0xA9B1B8, casing: 0x1C1C1E)

    /// Opacity of a tier's strokes (the same in both appearances).
    public static func opacity(of tier: RoadTier) -> Double {
        switch tier {
        case .major: 1.0
        case .secondary: 0.85
        case .minor: 0.72
        case .path: 0.62
        }
    }

    /// Stroke width in screen pixels at the zoom the vector map and the tiles are used at (20 m/px and above; the vector map widens
    /// strokes when zoomed far in, see `MapDrawing`).
    public static func lineWidth(of tier: RoadTier) -> Double {
        switch tier {
        case .major: 2.4
        case .secondary: 1.7
        case .minor: 1.1
        case .path: 0.8
        }
    }

    /// How much wider strokes are drawn when zoomed in: 1.6x below 3 m/px, 1.25x below 8 m/px, else 1. The vector map applies it to its
    /// strokes at the camera's zoom, the tiles at their level's zoom (so the 5 m/px level, 1.25x, continues the vector map).
    public static func detailBoost(metersPerPixel: CGFloat) -> Double {
        metersPerPixel < 3 ? 1.6 : (metersPerPixel < 8 ? 1.25 : 1.0)
    }

    /// Width of a tier that is drawn as coverage fill or in a tile: never thinner than one pixel (a thinner line is a faint blur).
    public static func fillLineWidth(of tier: RoadTier) -> Double { max(lineWidth(of: tier), 1.0) }

    /// The colour `ink` at `opacity` shows on `land` (0xRRGGBB, rounded per channel).
    public static func composite(_ appearance: Appearance, opacity: Double) -> UInt32 {
        mix(appearance.ink, over: appearance.land, share: opacity)
    }

    /// `share` of `color` and the rest of `base` (0xRRGGBB, rounded per channel).
    public static func mix(_ color: UInt32, over base: UInt32, share: Double) -> UInt32 {
        var result: UInt32 = 0
        for shift in [UInt32(16), 8, 0] {
            let top = Double((color >> shift) & 0xFF), bottom = Double((base >> shift) & 0xFF)
            result |= UInt32((top * share + bottom * (1 - share)).rounded()) << shift
        }
        return result
    }

    /// The accent for text and icons (0xRRGGBB): mixed with some black in light mode and some white in dark mode, for contrast.
    public static func accentText(_ accent: UInt32, isDark: Bool) -> UInt32 {
        mix(accent, over: isDark ? 0xFFFFFF : 0x000000, share: 0.72)
    }

    /// Text and icons on an accent fill: white, as macOS draws it, unless white is below 3:1 against the accent; then black, which is
    /// at least 7:1 on such a light accent.
    public static func onAccent(_ accent: UInt32) -> UInt32 {
        contrast(0xFFFFFF, accent) < 3 ? 0x000000 : 0xFFFFFF
    }

    /// The selected route's colour for a system accent colour (0xRRGGBB). A coloured accent is used as it is: its hue separates it from
    /// the grey roads. A grey accent (Graphite) has no hue, so it is moved nearly all the way to black in light mode and to white in dark
    /// mode; unchanged it would be paler than the major roads.
    public static func routeInk(accent: UInt32, isDark: Bool) -> UInt32 {
        let channels = [accent >> 16 & 0xFF, accent >> 8 & 0xFF, accent & 0xFF]
        let isGrey = channels.max()! - channels.min()! < 24
        return isGrey ? mix(accent, over: isDark ? 0xFFFFFF : 0x000000, share: 0.1) : accent
    }

    /// Relative luminance (WCAG 2).
    public static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((hex >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// WCAG 2 contrast ratio of two colours (1...21).
    public static func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The contrast of each tier's stroke colour against the land of `appearance`.
    public static func contrast(of tier: RoadTier, in appearance: Appearance) -> Double {
        contrast(composite(appearance, opacity: opacity(of: tier)), appearance.land)
    }

    /// Human-readable table of the contrast ratios (for the test log).
    public static var contrastTable: String {
        [("light", light), ("dark", dark)].map { name, appearance in
            name + ": " + RoadTier.allCases.map { String(format: "%@ %.2f", String(describing: $0), contrast(of: $0, in: appearance)) }.joined(separator: ", ")
        }.joined(separator: "; ")
    }
}
