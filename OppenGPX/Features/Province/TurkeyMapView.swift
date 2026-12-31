import SwiftUI

/// A province outline as a SwiftUI path in the map plane (built once, then only transformed).
struct ProvincePath: Sendable {
    let code: String
    let path: Path
}

/// Caches the projected paths of all provinces so drawing never rebuilds geometry.
@MainActor
final class MapPathCache {
    private var paths: [ProvincePath] = []
    private var source: Int = -1

    func paths(for data: TurkeyMapData) -> [ProvincePath] {
        let signature = data.outlines.count &* 31 &+ data.outlines.reduce(0) { $0 &+ ($1.polygons.first?.first?.count ?? 0) }
        if signature != source {
            paths = data.outlines.map { outline in
                var path = Path()
                for polygon in outline.polygons {
                    for ring in polygon where ring.count >= 3 {
                        path.addLines(ring)
                        path.closeSubpath()
                    }
                }
                return ProvincePath(code: outline.code, path: path)
            }
            source = signature
        }
        return paths
    }
}

/// The Turkey overview map, drawn locally with Canvas from the packs' display polygons. Hover
/// highlights a province, a click selects it (selected province: accent fill).
struct TurkeyMapView: View {
    let data: TurkeyMapData
    let selection: ProvinceSelectionModel
    @State private var cache = MapPathCache()

    private static let padding: CGFloat = 12

    var body: some View {
        // Read the observable state here (not inside the Canvas closure) so changes redraw the map.
        let selected = selection.selectedCode
        let hovered = selection.hoveredCode
        let paths = cache.paths(for: data)
        GeometryReader { geometry in
            let viewport = MapViewport(bounds: data.bounds, size: geometry.size, padding: Self.padding)
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous)
                    .fill(AppTheme.mapSea)
                Canvas { context, _ in
                    draw(paths, in: &context, viewport: viewport, selected: selected, hovered: hovered)
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    let code: String?
                    switch phase {
                    case let .active(location): code = data.provinceCode(at: viewport.mapPoint(fromView: location))
                    case .ended: code = nil
                    }
                    if selection.hoveredCode != code { selection.hoveredCode = code }
                }
                .gesture(SpatialTapGesture().onEnded { event in
                    if let code = data.provinceCode(at: viewport.mapPoint(fromView: event.location)) {
                        selection.select(code)
                    }
                })
                caption(hovered: selection.hovered, selected: selection.selected)
                    .padding(10)
                Text("province.map.attribution")
                    .font(.caption2)
                    .foregroundStyle(AppTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: AppTheme.Radius.card, style: .continuous))
        }
        .debugProbeMap()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("province.map.a11y"))
        .accessibilityHint(Text("province.map.hint"))
    }

    private func draw(_ paths: [ProvincePath], in context: inout GraphicsContext, viewport: MapViewport,
                      selected: String?, hovered: String?) {
        context.translateBy(x: viewport.offset.x, y: viewport.offset.y)
        context.scaleBy(x: viewport.scale, y: viewport.scale)
        let hairline = 0.8 / viewport.scale
        var selectedPath: ProvincePath?
        for item in paths {
            if item.code == selected {
                selectedPath = item
                continue
            }
            let fill = item.code == hovered ? AppTheme.mapLandHover : AppTheme.mapLand
            context.fill(item.path, with: .color(fill), style: FillStyle(eoFill: true))
            context.stroke(item.path, with: .color(AppTheme.mapOutline), lineWidth: hairline)
        }
        if let selectedPath {
            context.fill(selectedPath.path, with: .color(AppTheme.accent), style: FillStyle(eoFill: true))
            context.stroke(selectedPath.path, with: .color(AppTheme.mapSelectedOutline), lineWidth: 1.6 / viewport.scale)
        }
    }

    @ViewBuilder
    private func caption(hovered: ProvinceItem?, selected: ProvinceItem?) -> some View {
        if let province = hovered ?? selected {
            HStack(spacing: 6) {
                Text(verbatim: province.plateText)
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.textSecondary)
                Text(verbatim: province.nameTr)
                    .fontWeight(.semibold)
                    .foregroundStyle(AppTheme.textPrimary)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
        } else {
            Text("province.map.hint")
                .font(.callout)
                .foregroundStyle(AppTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
        }
    }
}
