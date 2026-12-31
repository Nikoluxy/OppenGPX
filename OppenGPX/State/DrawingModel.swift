import Foundation
import Observation

/// What the matcher would do with the current drawing.
public enum DrawingValidation: Equatable, Sendable {
    /// Nothing drawn yet.
    case empty
    /// The drawing is rejected by `ShapeNormalizer` (too short, too small, ...).
    case invalid(ShapeError)
    /// The shape the matcher will see.
    case valid(NormalizedShape)
}

/// A restorable drawing state (one undo step).
struct DrawingSnapshot: Equatable, Sendable {
    var strokes: [[ShapePoint]]
    var template: ShapeTemplate?
}

/// The undoable drawing actions; each has a String Catalog key for the Edit menu's "Undo <action>".
public enum DrawingAction: CaseIterable, Sendable {
    case addStroke, applyTemplate, clear

    public var catalogKey: String {
        switch self {
        case .addStroke: return "draw.action.stroke"
        case .applyTemplate: return "draw.action.template"
        case .clear: return "draw.action.clear"
        }
    }
}

/// The drawing board: strokes in normalised board coordinates (0...1 on both axes, y down) and the
/// validation result. Because the board keeps a fixed 1:1 aspect in the UI, resizing the window never
/// distorts a drawing.
///
/// Undo/redo is registered with an `UndoManager` (the window's, via `attach(undoManager:)`), so the
/// system Edit > Undo / Redo items and Cmd+Z / Shift+Cmd+Z work for the drawing while a focused text
/// field keeps its own text undo (the field editor registers with the same manager and handles Cmd+Z
/// itself while it is first responder). Without an attached manager nothing is undoable.
@MainActor
@Observable
public final class DrawingModel {
    /// Strokes shorter than this (board units) are taps, not strokes.
    public static let minimumStrokeLength = 0.005
    /// A new point closer than this to the previous one is dropped (keeps the stroke compact).
    public static let minimumPointSpacing = 0.002
    /// Undo levels kept in the attached manager.
    public static let historyLimit = 100

    /// Committed strokes.
    public private(set) var strokes: [[ShapePoint]] = []
    /// The stroke being drawn right now (empty when the pointer is up).
    public private(set) var activeStroke: [ShapePoint] = []
    /// Set while the drawing is exactly a built-in template.
    public private(set) var template: ShapeTemplate?
    public private(set) var validation: DrawingValidation = .empty
    /// Whether the faint "what the matcher sees" overlay is shown (view preference).
    public var showsPreview = false
    /// Bumped whenever the attached manager's history changes, so views reading `canUndo` / `canRedo` refresh
    /// (`UndoManager` itself is not observable).
    public private(set) var historyRevision = 0
    /// Localizes the action names shown in the Edit menu ("Geri Al Çizgi ekle"); set by the view layer.
    @ObservationIgnored public var localizer = L10n()
    /// Called after an undo or redo changed the drawing (the app shows the Draw mode then).
    @ObservationIgnored public var onHistoryApplied: (() -> Void)?

    @ObservationIgnored public private(set) weak var undoManager: UndoManager?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    public init() {}

    /// Registers future drawing actions with `undoManager` (the window's). Pass nil to detach.
    public func attach(undoManager newManager: UndoManager?) {
        guard newManager !== undoManager else { return }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        undoManager = newManager
        guard let newManager else { return }
        newManager.levelsOfUndo = Self.historyLimit
        let names: [Notification.Name] = [.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange,
                                          .NSUndoManagerDidCloseUndoGroup]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: newManager, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.historyRevision &+= 1 }
            }
        }
        historyRevision &+= 1
    }

    // MARK: State

    public var isDrawing: Bool { !activeStroke.isEmpty }
    /// Anything on the board (committed or in progress).
    public var hasContent: Bool { !strokes.isEmpty || !activeStroke.isEmpty }
    public var canUndo: Bool {
        _ = historyRevision
        return !isDrawing && (undoManager?.canUndo ?? false)
    }

    public var canRedo: Bool {
        _ = historyRevision
        return !isDrawing && (undoManager?.canRedo ?? false)
    }

    /// The normalised shape, when the drawing is valid.
    public var normalizedShape: NormalizedShape? {
        if case let .valid(shape) = validation { return shape }
        return nil
    }

    /// The reason the (non-empty) drawing cannot be matched.
    public var validationError: ShapeError? {
        if case let .invalid(error) = validation { return error }
        return nil
    }

    // MARK: Drawing

    /// Starts a stroke at `point` (board coordinates, clamped to the board).
    public func beginStroke(at point: ShapePoint) {
        if isDrawing { endStroke() }
        activeStroke = [Self.clamped(point)]
    }

    /// Adds a point to the stroke in progress.
    public func extendStroke(to point: ShapePoint) {
        guard let last = activeStroke.last else { return }
        let next = Self.clamped(point)
        if next.distance(to: last) >= Self.minimumPointSpacing { activeStroke.append(next) }
    }

    /// Finishes the stroke in progress. Taps and tiny scribbles are discarded.
    public func endStroke(at point: ShapePoint? = nil) {
        if let point { extendStroke(to: point) }
        let stroke = activeStroke
        activeStroke = []
        guard stroke.count >= 2, Self.pathLength(stroke) >= Self.minimumStrokeLength else { return }
        commit(.addStroke) {
            strokes.append(stroke)
            template = nil
        }
    }

    /// Replaces the drawing with a template (undoable).
    public func applyTemplate(_ newTemplate: ShapeTemplate) {
        cancelStroke()
        guard template != newTemplate || strokes.count != 1 else { return }
        commit(.applyTemplate) {
            strokes = newTemplate.strokes
            template = newTemplate
        }
    }

    /// Removes everything (undoable; the UI asks for confirmation first when `hasContent`).
    public func clear() {
        cancelStroke()
        guard !strokes.isEmpty else { return }
        commit(.clear) {
            strokes = []
            template = nil
        }
    }

    /// Drops the stroke in progress without committing it.
    public func cancelStroke() {
        activeStroke = []
    }

    /// Undoes the most recent action of the attached manager (what Cmd+Z does).
    public func undo() {
        guard canUndo else { return }
        undoManager?.undo()
    }

    public func redo() {
        guard canRedo else { return }
        undoManager?.redo()
    }

    // MARK: Preview overlay

    /// The normalised shape drawn back onto the board: polylines in board coordinates (y down),
    /// scaled and centred on the drawing's bounding box, split at connector segments so the gaps
    /// between strokes stay empty. Empty unless the drawing is valid.
    public var previewPolylines: [[ShapePoint]] {
        guard let shape = normalizedShape else { return [] }
        let raw = strokes.flatMap { $0 }
        guard let minX = raw.map(\.x).min(), let maxX = raw.map(\.x).max(),
              let minY = raw.map(\.y).min(), let maxY = raw.map(\.y).max() else { return [] }
        let side = max(maxX - minX, maxY - minY)
        let centerX = (minX + maxX) / 2, centerY = (minY + maxY) / 2
        let jumps = Set(shape.jumpSegments)
        var polylines: [[ShapePoint]] = []
        var current: [ShapePoint] = []
        for index in 0..<shape.points.count {
            let point = shape.points[index]
            current.append(ShapePoint(x: centerX + point.x * side, y: centerY - point.y * side))
            if index < shape.points.count - 1, jumps.contains(index) {
                polylines.append(current)
                current = []
            }
        }
        if !current.isEmpty { polylines.append(current) }
        return polylines.filter { $0.count >= 2 }
    }

    // MARK: Internals

    private var snapshot: DrawingSnapshot { DrawingSnapshot(strokes: strokes, template: template) }

    /// Applies `change`, validates, and registers the inverse with the undo manager as one named step.
    private func commit(_ action: DrawingAction, change: () -> Void) {
        let before = snapshot
        change()
        revalidate()
        registerUndo(restoring: before, action: action)
    }

    private func registerUndo(restoring previous: DrawingSnapshot, action: DrawingAction) {
        guard let manager = undoManager else { return }
        // A new action is its own group, opened and closed here (no dependence on the run loop turn); while undoing or
        // redoing the manager groups the opposite registration itself. Groups the manager opened per event are closed by
        // the run loop at the end of each event, so two actions in two events never merge; closing a group we did not
        // open would raise NSInternalInconsistencyException, so we never do.
        let opensGroup = !manager.isUndoing && !manager.isRedoing
        if opensGroup { manager.beginUndoGrouping() }
        manager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                let current = model.snapshot
                model.restore(previous)
                model.registerUndo(restoring: current, action: action)   // becomes the redo (or undo) entry
                model.onHistoryApplied?()
            }
        }
        manager.setActionName(localizer.string(action.catalogKey))
        if opensGroup { manager.endUndoGrouping() }
    }

    private func restore(_ state: DrawingSnapshot) {
        activeStroke = []
        strokes = state.strokes
        template = state.template
        revalidate()
    }

    private func revalidate() {
        guard !strokes.isEmpty else { validation = .empty; return }
        do {
            // Templates are exact outlines: normalise them without simplification or smoothing.
            let shape = try template?.normalizedShape()
                ?? ShapeNormalizer.normalize(strokes: strokes, options: .drawing)
            validation = .valid(shape)
        } catch let error as ShapeError {
            validation = .invalid(error)
        } catch {
            validation = .invalid(.invalidPoint)
        }
    }

    private static func clamped(_ point: ShapePoint) -> ShapePoint {
        ShapePoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }

    private static func pathLength(_ stroke: [ShapePoint]) -> Double {
        zip(stroke, stroke.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }
}
