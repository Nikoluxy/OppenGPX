import Foundation
import Observation

/// How the shape of the next search is made: drawn on the board, or typed.
public enum InputMode: String, CaseIterable, Sendable {
    case draw, write

    public var catalogKey: String {
        switch self {
        case .draw: return "mode.draw"
        case .write: return "mode.write"
        }
    }
}

/// What the typed text gives.
public enum TextValidation: Equatable, Sendable {
    case empty
    case invalid(TextShapeError)
    case valid(TextShape)
}

/// The text path as the preview board draws it: grid units, x right, y **down**, from the top left of its bounds.
public struct TextPreview: Equatable, Sendable {
    /// Letter strokes (walked-again strokes lie on them and are not repeated).
    public let strokes: [[ShapePoint]]
    /// Connectors, each once (drawn dashed).
    public let connectors: [[ShapePoint]]
    public let start: ShapePoint
    public let end: ShapePoint
    public let width: Double
    public let height: Double

    init(path: TextPath) {
        let all = path.segments.flatMap { [$0.from, $0.to] }
        let minX = all.map(\.x).min() ?? 0, maxX = all.map(\.x).max() ?? 0
        let minY = all.map(\.y).min() ?? 0, maxY = all.map(\.y).max() ?? 0
        func point(_ p: FontPoint) -> ShapePoint { ShapePoint(x: p.x - minX, y: maxY - p.y) }
        var strokes: [[ShapePoint]] = []
        var connectors: [[ShapePoint]] = []
        var previous: FontPoint?
        for segment in path.segments {
            switch segment.kind {
            case .stroke:
                if previous == segment.from, !strokes.isEmpty {
                    strokes[strokes.count - 1].append(point(segment.to))
                } else {
                    strokes.append([point(segment.from), point(segment.to)])
                }
                previous = segment.to
            case .connector:
                if !segment.isRepeat { connectors.append([point(segment.from), point(segment.to)]) }
                previous = nil
            case .retrace:
                previous = nil
            }
        }
        self.strokes = strokes
        self.connectors = connectors
        start = point(path.start)
        end = point(path.end)
        width = maxX - minX
        height = maxY - minY
    }
}

/// The Write mode of the drawing step: the typed text, its path and the route length.
///
/// Size: until the size control is used, the letters are `defaultLetterHeightMeters` high and the route length
/// follows from the text. A chosen route length is kept while the text changes and clamped to what the current
/// text allows (at least `TextShape.minimumLetterHeightMeters` letters, at most 30 km).
///
/// Undo: typing is undone by the text field itself; only `clear()` (the clear button and ⌘N) is registered
/// with the window's undo manager, as one step.
@MainActor
@Observable
public final class TextModel {
    public static let defaultLetterHeightMeters = 500.0
    public static let maximumLength = TextInput.defaultMaximumLength
    /// The size control moves in steps of this many kilometres.
    public static let sizeStepKm = 0.5

    /// Exactly what the user typed.
    public var text = "" {
        didSet { if text != oldValue { revalidate() } }
    }
    public private(set) var validation: TextValidation = .empty
    /// The route length set with the size control; nil: letters of the default height.
    public private(set) var chosenRouteKm: Double?
    /// Localizes the action name shown in the Edit menu; set by the view layer.
    @ObservationIgnored public var localizer = L10n()
    @ObservationIgnored public private(set) weak var undoManager: UndoManager?
    /// Called after an undo or redo changed the text (the app shows the Write mode then).
    @ObservationIgnored public var onHistoryApplied: (() -> Void)?

    public init() {}

    public func attach(undoManager newManager: UndoManager?) {
        undoManager = newManager
    }

    // MARK: Text

    public var hasContent: Bool { !text.isEmpty }

    public var textShape: TextShape? {
        if case let .valid(shape) = validation { return shape }
        return nil
    }

    /// Characters as the limit counts them: outer spaces dropped, runs of spaces counted once.
    public var characterCount: Int {
        text.precomposedStringWithCanonicalMapping.split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ").count
    }

    public var preview: TextPreview? { textShape.map { TextPreview(path: $0.path) } }

    /// Why no search is possible with the (non-empty) text.
    public var problem: UIMessage? {
        switch validation {
        case .empty: return nil
        case let .invalid(error): return UIMessages.message(for: error)
        case let .valid(shape):
            guard !shape.fitsLengthLimit else { return nil }
            return UIMessages.message(for: .textDoesNotFit(minimumRouteKm: shape.minimumRouteKm,
                                                           maximumKm: ShapeSizing.allowedRangeKm.upperBound))
        }
    }

    // MARK: Size

    /// The size of the next search (nil while there is no usable text).
    public var size: TextSize? {
        guard let shape = textShape, shape.fitsLengthLimit else { return nil }
        let upper = ShapeSizing.allowedRangeKm.upperBound
        let wanted = chosenRouteKm ?? shape.totalKm(letterHeightMeters: Self.defaultLetterHeightMeters)
        let km = min(max(wanted, shape.minimumRouteKm), upper)
        return try? shape.size(.routeLength(km: km))
    }

    /// The range of the size control: from the first step at or above the shortest legible route up to 30 km.
    /// nil when there is no usable text or nothing to choose.
    public var routeKmRange: ClosedRange<Double>? {
        guard let shape = textShape, shape.fitsLengthLimit else { return nil }
        let upper = ShapeSizing.allowedRangeKm.upperBound
        let lower = (shape.minimumRouteKm / Self.sizeStepKm - 1e-9).rounded(.up) * Self.sizeStepKm
        return lower < upper ? lower...upper : nil
    }

    public var usesDefaultSize: Bool { chosenRouteKm == nil }

    /// Sets the route length from the size control (steps of 0.5 km, clamped to the range of the current text).
    public func setRouteKm(_ value: Double) {
        guard value.isFinite, let range = routeKmRange else { return }
        let snapped = (value / Self.sizeStepKm).rounded() * Self.sizeStepKm
        chosenRouteKm = min(max(snapped, range.lowerBound), range.upperBound)
    }

    public func useDefaultSize() {
        chosenRouteKm = nil
    }

    // MARK: Clearing (undoable)

    private struct Snapshot: Sendable {
        let text: String
        let chosenRouteKm: Double?
    }

    /// Empties the text and returns to the default size, as one undo step.
    public func clear() {
        guard hasContent else { return }
        let before = Snapshot(text: text, chosenRouteKm: chosenRouteKm)
        apply(Snapshot(text: "", chosenRouteKm: nil))
        registerUndo(restoring: before)
    }

    private func apply(_ snapshot: Snapshot) {
        text = snapshot.text
        chosenRouteKm = snapshot.chosenRouteKm
    }

    private func registerUndo(restoring previous: Snapshot) {
        guard let manager = undoManager else { return }
        // Its own named group, like the drawing actions (see `DrawingModel`).
        let opensGroup = !manager.isUndoing && !manager.isRedoing
        if opensGroup { manager.beginUndoGrouping() }
        manager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                let current = Snapshot(text: model.text, chosenRouteKm: model.chosenRouteKm)
                model.apply(previous)
                model.registerUndo(restoring: current)
                model.onHistoryApplied?()
            }
        }
        manager.setActionName(localizer.string("write.action.clear"))
        if opensGroup { manager.endUndoGrouping() }
    }

    private func revalidate() {
        do {
            validation = .valid(try TextShape(text, maximumLength: Self.maximumLength))
        } catch let error as TextShapeError {
            validation = error == .emptyText ? .empty : .invalid(error)
        } catch {
            validation = .invalid(.invalidOptions("\(error)"))
        }
    }
}
