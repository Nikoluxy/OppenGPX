#if DEBUG && os(macOS)
import SwiftUI

/// Debug-only: views publish their frame (SwiftUI global space, origin top-left of the window content)
/// so the synthetic-input self-test in `DebugScenes` can aim at them. Not compiled into Release builds.
enum DebugProbe {
    nonisolated(unsafe) static var board = CGRect.zero
    nonisolated(unsafe) static var map = CGRect.zero
    /// Seconds spent in the map's Canvas draw closure, one entry per redraw (cleared by the benchmark scene).
    nonisolated(unsafe) static var mapDrawSeconds: [Double] = []
    /// Start time (uptime seconds) of each redraw, to measure how often the map is really redrawn.
    nonisolated(unsafe) static var mapDrawStamps: [Double] = []
    /// Debug map modes for the coverage shots: draw every edge with no level of detail, thinning or raster; hide the route layers.
    nonisolated(unsafe) static var referenceMode = false
    nonisolated(unsafe) static var hideRouteLayers = false
    /// How often `AppCommands.body` and the commands bridge ran (diagnostics for the menu bar's enabled states).
    /// Registered by the open export sheet: runs the same code as its Save… button (the debug driver cannot reach SwiftUI buttons through
    /// the accessibility tree reliably).
    nonisolated(unsafe) static var exportSave: (() -> Void)?
    nonisolated(unsafe) static var commandsBodyRuns = 0
    nonisolated(unsafe) static var bridgeFires = 0
}

func debugCountCommandsBody() { DebugProbe.commandsBodyRuns += 1 }
func debugCountBridge() { DebugProbe.bridgeFires += 1 }

/// Lets a Debug build show what a Release build shows on the error screens (for screenshots).
func debugHidesDeveloperDetail() -> Bool { ProcessInfo.processInfo.arguments.contains("-ogpx-debug-release-diagnostics") }

/// Times one map redraw (Canvas closure) in debug builds.
func debugMeasureMapDraw(_ body: () -> Void) {
    let start = DispatchTime.now().uptimeNanoseconds
    DebugProbe.mapDrawStamps.append(Double(start) / 1e9)
    body()
    DebugProbe.mapDrawSeconds.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
}

extension View {
    func debugProbeBoard() -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DebugProbe.board = $0 }
    }

    func debugProbeExport(save: @escaping () -> Void) -> some View {
        onAppear { DebugProbe.exportSave = save }.onDisappear { DebugProbe.exportSave = nil }
    }

    func debugProbeMap() -> some View {
        onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DebugProbe.map = $0 }
    }
}
#else
import SwiftUI

extension View {
    func debugProbeExport(save: @escaping () -> Void) -> some View { self }
    func debugProbeBoard() -> some View { self }
    func debugProbeMap() -> some View { self }
}

func debugMeasureMapDraw(_ body: () -> Void) { body() }
func debugCountCommandsBody() {}
func debugCountBridge() {}
func debugHidesDeveloperDetail() -> Bool { false }
#endif
