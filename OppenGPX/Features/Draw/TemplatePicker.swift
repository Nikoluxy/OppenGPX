import SwiftUI

extension ShapeTemplate {
    var titleKey: LocalizedStringKey {
        switch self {
        case .heart: "draw.template.heart"
        case .circle: "draw.template.circle"
        case .square: "draw.template.square"
        case .triangle: "draw.template.triangle"
        case .star: "draw.template.star"
        }
    }
}

/// Thumbnail buttons for the built-in templates; choosing one replaces the drawing (undoable).
struct TemplatePicker: View {
    let drawing: DrawingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("draw.templates")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.textSecondary)
            HStack(spacing: 8) {
                ForEach(ShapeTemplate.allCases, id: \.self) { template in
                    TemplateButton(template: template, isSelected: drawing.template == template) {
                        drawing.applyTemplate(template)
                    }
                }
            }
        }
    }
}

private struct TemplateButton: View {
    let template: ShapeTemplate
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            StrokeThumbnail(strokes: template.strokes,
                            color: isSelected ? AppTheme.accentText : AppTheme.textPrimary,
                            lineWidth: 2.2)
                .frame(width: 46, height: 46)
                .background(isSelected ? AppTheme.accentSoft : AppTheme.surface,
                            in: RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AppTheme.Radius.control, style: .continuous)
                        .strokeBorder(isSelected ? AppTheme.accent : AppTheme.border, lineWidth: isSelected ? 1.6 : 1)
                }
        }
        .buttonStyle(.plain)
        .help(Text(template.titleKey))
        .accessibilityLabel(Text(template.titleKey))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
