import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Central design tokens for the ÖppenGPX theme: neutral greys plus the user's system accent colour. Views use these tokens only; no
/// hard-coded colours elsewhere. Every colour has a light and a dark value.
enum AppTheme {
    // MARK: Colours

    /// The accent colour the user chose in System Settings (the app defines none of its own).
    static let accent = Color.accentColor
    /// The accent for text and icons on the window background: darker in light mode, lighter in dark mode, for contrast.
    static let accentText = Color(fromAccent: MapRoadStyle.accentText)
    /// A faint accent wash for hover and selected backgrounds.
    static let accentSoft = Color(fromAccent: { MapRoadStyle.mix($0, over: $1 ? 0x1C1C1E : 0xFFFFFF, share: 0.14) })
    /// Text on an accent fill: white, or black where white is too weak on the accent of the appearance.
    static let onAccent = Color(fromAccent: { accent, _ in MapRoadStyle.onAccent(accent) })

    static let background = Color(light: 0xFFFFFF, dark: 0x1C1C1E)
    static let surface = Color(light: 0xF7F7F7, dark: 0x262628)
    static let card = Color(light: 0xFFFFFF, dark: 0x2C2C2E)
    static let textPrimary = Color(light: 0x0D0D0D, dark: 0xF2F2F2)
    static let textSecondary = Color(light: 0x6B6B6B, dark: 0xA1A1A6)
    static let border = Color(light: 0xE6E6E6, dark: 0x3A3A3C)
    static let warning = Color(light: 0xB45309, dark: 0xF5A524)
    /// The background of a warning.
    static let warningSoft = Color(light: 0xFCF3E3, dark: 0x3A2F1C)

    // Map
    static let mapSea = Color(light: 0xEEF3F6, dark: 0x1F262B)
    static let mapLand = Color(light: MapRoadStyle.light.land, dark: MapRoadStyle.dark.land)
    static let mapLandHover = Color(fromAccent: {
        MapRoadStyle.mix($0, over: ($1 ? MapRoadStyle.dark : MapRoadStyle.light).land, share: 0.3)
    })
    static let mapOutline = Color(light: 0xB9BEC3, dark: 0x5A5F65)
    /// The line around the selected province.
    static let mapSelectedOutline = Color.white

    // Schematic map (results)
    /// The road ink: every tier is this colour at `MapRoadStyle.opacity(of:)` (hex values and contrast ratios live in `MapRoadStyle`,
    /// the state-layer type the tests check; the land it is drawn on is `mapLand`).
    static let mapRoadInk = Color(light: MapRoadStyle.light.ink, dark: MapRoadStyle.dark.ink)
    static func mapRoad(_ tier: RoadTier) -> Color { mapRoadInk.opacity(MapRoadStyle.opacity(of: tier)) }
    static let mapBoundary = Color(light: 0x9AA3AA, dark: 0x7C848B)
    /// The selected route: the accent colour, or a stronger grey when the accent is grey (`MapRoadStyle.routeInk`).
    static let routeInk = Color(fromAccent: MapRoadStyle.routeInk)
    /// The routes on the result cards that are not selected.
    static let routeInkUnselected = Color(light: 0x6B6B6B, dark: 0xA1A1A6)
    static let routeCasing = Color(light: MapRoadStyle.light.casing, dark: MapRoadStyle.dark.casing)
    static let routeStart = Color(light: 0x1E8E55, dark: 0x4CC38A)

    // Quality bands
    static let bandVeryGood = Color(light: 0x1E7F4D, dark: 0x4CC38A)
    static let bandGood = Color(light: 0x8A5A00, dark: 0xF5A524)
    static let bandRough = Color(light: 0x6B6B6B, dark: 0xA1A1A6)

    // Drawing board
    static let boardGrid = Color(light: 0xECECEC, dark: 0x333336)
    static let drawingInk = accent
    static let previewInk = Color(light: 0x5B6770, dark: 0xB0B8BF)

    // MARK: Metrics

    enum Radius {
        static let card: CGFloat = 12
        static let control: CGFloat = 8
    }

    enum Spacing {
        static let small: CGFloat = 8
        static let medium: CGFloat = 16
        static let large: CGFloat = 24
    }

    /// Window minimum size (macOS).
    static let minimumWindowSize = CGSize(width: 900, height: 640)
    static let defaultWindowSize = CGSize(width: 1120, height: 760)
    static let sidePanelWidth: CGFloat = 300
}

/// `AppTheme.onAccent` for the label of a prominent or switched-on button. Only while the button shows its accent fill: in an inactive window and when
/// the button is disabled the system draws another fill, and its own label colour fits that.
private struct OnAccentLabel: ViewModifier {
    let isFilled: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var activeState

    func body(content: Content) -> some View {
        if isFilled && isEnabled && activeState != .inactive {
            content.foregroundStyle(AppTheme.onAccent)
        } else {
            content
        }
    }
}

extension View {
    /// For the label of a `.borderedProminent` button tinted with the accent, or of a toggle button (`isFilled`: it is on).
    func onAccentLabel(isFilled: Bool = true) -> some View { modifier(OnAccentLabel(isFilled: isFilled)) }
}

extension Color {
    /// An sRGB colour from a 0xRRGGBB value.
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    /// A colour derived from the system accent colour: `derive` gets the accent of the appearance (0xRRGGBB) and whether it is dark.
    init(fromAccent derive: @escaping @Sendable (_ accent: UInt32, _ isDark: Bool) -> UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            var accent: UInt32 = 0
            appearance.performAsCurrentDrawingAppearance {
                guard let color = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return }
                for component in [color.redComponent, color.greenComponent, color.blueComponent] {
                    accent = accent << 8 | UInt32((min(max(component, 0), 1) * 255).rounded())
                }
            }
            return NSColor(Color(hex: derive(accent, isDark)))
        })
    }

    /// A colour that follows the system appearance.
    init(light: UInt32, dark: UInt32) {
        #if canImport(AppKit)
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(Color(hex: isDark ? dark : light))
        })
        #elseif canImport(UIKit)
        self.init(uiColor: UIColor { traits in
            UIColor(Color(hex: traits.userInterfaceStyle == .dark ? dark : light))
        })
        #else
        self.init(hex: light)
        #endif
    }
}
