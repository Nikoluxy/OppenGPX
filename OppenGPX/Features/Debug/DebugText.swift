#if DEBUG && os(macOS)
import AppKit
import SwiftUI

/// Debug-only: drives the Write mode in the real window.
///
///     -ogpx-debug-scene write-screens        Write mode screenshots (empty, a word, an error), light and dark
///     -ogpx-debug-scene text-selftest        typing, mode switching, undo/redo and ⌘N with synthesized key events
///     -ogpx-debug-scene text-e2e             three words in Istanbul and Ankara: type, ⌘R, results, export; light and dark
///
/// Output lines start with `TEXT`. Not compiled into Release builds.
@MainActor
extension DebugScenes {
    private static func type(_ text: String, with driver: Driver) async {
        for character in text {
            driver.key(String(character), flags: character.isUppercase ? [.shift] : [], keyCode: character == " " ? 49 : 0)
            await driver.pause(40)
        }
        await driver.pause(300)
    }

    private static func captureBoth(_ driver: Driver, _ window: NSWindow, _ name: String) async {
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (NSAppearance.Name.darkAqua, "dark")] {
            NSApp.appearance = NSAppearance(named: appearance)
            await driver.pause(600)
            driver.capture(window: window, named: "\(name)-\(suffix).png")
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        await driver.pause(200)
    }

    private static func prepared(_ model: AppModel) async -> (Driver, NSWindow)? {
        let driver = Driver(model: model)
        guard let window = driver.window else { report("TEXT FAIL no window"); return nil }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await driver.pause(700)
        return (driver, window)
    }

    /// What the in-process accessibility probe reaches (only part of the SwiftUI tree is reachable in process).
    private static func auditAccessibility(_ driver: Driver, _ window: NSWindow, _ name: String) async {
        let audit = await driver.settledAudit(window.contentView ?? NSView(), name: name)
        report("TEXT AX \(name): \(audit.controls) controls reached, \(audit.unlabeled.count) without a label")
        for finding in audit.unlabeled { report("TEXT AX \(name) unlabeled \(finding.role) \(finding.path)") }
        for line in audit.lines where !line.hasSuffix("''") { report("TEXT AX \(name) \(line)") }
    }

    static func writeScreens(model: AppModel) async {
        guard let (driver, window) = await prepared(model) else { return }
        // The window frame is saved by the system; it is put back after the minimum-size shots.
        let frame = window.frame
        model.selection.select("TR-34")
        model.go(to: .draw)
        model.inputMode = .write
        await driver.pause(600)
        await captureBoth(driver, window, "write-empty")
        model.writing.text = "İstanbul"
        await captureBoth(driver, window, "write-word")
        await auditAccessibility(driver, window, "write")
        model.writing.text = "ALİ VELİ"
        model.writing.setRouteKm(18)
        await captureBoth(driver, window, "write-chosen-size")
        model.writing.text = "AB?ß"
        await captureBoth(driver, window, "write-error")
        // The smallest window the app allows: the write step and the results of a ten-character text.
        window.setContentSize(AppTheme.minimumWindowSize)
        model.writing.useDefaultSize()
        model.writing.text = "ALİ VELİ"
        await driver.pause(600)
        await captureBoth(driver, window, "write-minimum-window")
        model.writing.text = "TOPKAPI 34"
        await driver.pause(300)
        model.findRoutes()
        _ = await driver.waitUntil(90_000, { model.run.state == .finished })
        _ = await driver.waitUntil(30_000) { model.browser.scene != nil || (model.run.results?.items.isEmpty ?? true) }
        await driver.pause(2_500)
        await captureBoth(driver, window, "results-minimum-window")
        window.setFrame(frame, display: true)
        await driver.pause(500)
        report("TEXT DONE")
    }

    static func textSelfTest(model: AppModel) async {
        guard let (driver, window) = await prepared(model) else { return }
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            report("TEXT \(condition ? "PASS" : "FAIL") \(message)")
            if !condition { failures += 1 }
        }
        let undoNames = { (window.undoManager?.canUndo ?? false) ? (window.undoManager?.undoActionName ?? "") : "-" }
        func command(_ key: String) async {
            driver.key(key)
            await driver.pause(500)
        }
        // A synthesized ⇧⌘Z does not reach Redo (it can act as Undo), so Edit > Redo is performed.
        func redo() async {
            let item = driver.menuItems().first { $0.item.action.map(NSStringFromSelector) == "redo:" }?.item
            if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
            await driver.pause(500)
        }

        model.selection.select("TR-39")
        model.go(to: .draw)
        await driver.pause(500)
        model.drawing.applyTemplate(.heart)
        await driver.pause(300)
        check(model.drawing.hasContent && model.canFindRoutes, "a template drawing exists before writing")

        model.inputMode = .write
        await driver.pause(700)
        check(window.firstResponder is NSTextView, "entering Write mode focuses the text field")
        check(!model.canFindRoutes, "no search with an empty text, although a drawing exists")
        await type("ankara", with: driver)
        check(model.writing.text == "ankara", "typed characters reach the field: '\(model.writing.text)'")
        check(model.writing.textShape?.path.text == "ANKARA" && model.canFindRoutes, "the text is uppercased and searchable")
        check(abs((model.writing.size?.letterHeightMeters ?? 0) - 500) < 1e-6, "default letter height 500 m")

        await command("z")
        check(model.writing.text != "ankara" && model.inputMode == .write, "⌘Z undoes typing in the field: '\(model.writing.text)'")
        check(model.drawing.hasContent, "undoing typing leaves the drawing alone")
        await redo()
        check(model.writing.text == "ankara", "Redo brings the typing back: '\(model.writing.text)'")

        model.inputMode = .draw
        await driver.pause(500)
        check(model.drawing.hasContent && model.currentRequest?.text == nil, "Draw mode still has the drawing")
        model.inputMode = .write
        await driver.pause(600)
        check(model.writing.text == "ankara", "Write mode keeps the text")

        await command("n")
        check(model.writing.text.isEmpty && model.inputMode == .write && model.step == .draw, "⌘N clears the text")
        check(model.drawing.hasContent, "⌘N in Write mode keeps the drawing")
        report("TEXT INFO undo action after ⌘N: '\(undoNames())'")
        await command("z")
        check(model.writing.text == "ankara" && model.inputMode == .write, "⌘Z brings the text back: '\(model.writing.text)'")
        await redo()
        check(model.writing.text.isEmpty, "Redo clears it again: '\(model.writing.text)'")
        await command("z")
        check(model.writing.text == "ankara", "and ⌘Z restores it once more")

        // The next undo is the drawing's template: the app must show Draw mode, not change a hidden drawing.
        var steps = 0
        while model.drawing.hasContent && steps < 12 {
            await command("z")
            steps += 1
        }
        check(!model.drawing.hasContent, "⌘Z eventually undoes the drawing (\(steps) more steps)")
        check(model.inputMode == .draw, "and the app switches to Draw mode to show it")
        await redo()
        check(model.drawing.hasContent && model.inputMode == .draw, "Redo brings the template back in Draw mode")

        model.inputMode = .write
        await driver.pause(600)
        model.writing.text = ""
        await driver.pause(300)
        await type("izmir", with: driver)
        check(model.writing.textShape?.path.text == "İZMİR", "lowercase i is the Turkish İ: \(model.writing.textShape?.path.text ?? "-")")
        // The key the menu item declares, after validating the menus as opening them would (a synthesized press right
        // after a change can miss the not yet refreshed menu).
        let delivered = await driver.shortcut(["Rotaları Bul", "Find Routes"], fallback: { model.findRoutesFromMenu() },
                                              effect: { model.step == .results })
        check(delivered, "⌘R searches the text from the focused field")
        check(await driver.waitUntil(60_000, { model.run.state == .finished }), "the search finishes")
        check(model.run.results?.request.text?.shape.path.text == "İZMİR", "the results belong to the text")
        check((model.run.results?.items.first?.letters.count ?? 0) == 5, "each letter has a legibility value")
        await command("n")
        check(model.step == .draw && model.writing.text.isEmpty && model.inputMode == .write, "⌘N on the results: Write mode, empty text")

        report(failures == 0 ? "TEXTSELFTEST ALL PASSED" : "TEXT \(failures) FAILURE(S)")
    }

    static func textEndToEnd(model: AppModel) async {
        guard let (driver, window) = await prepared(model) else { return }
        func say(_ line: String) { report("TEXT E2E \(line)") }
        let words = [("ankara", "ankara"), ("fatih", "fatih"), ("yavuz", "yavuz")]
        for code in ["TR-34", "TR-06"] {
            for (word, slug) in words {
                say("=== \(code) \(word) ===")
                model.go(to: .province)
                model.selection.select(code)
                model.next()
                model.inputMode = .write
                await driver.pause(600)
                model.writing.text = ""
                await driver.pause(300)
                await type(word, with: driver)
                guard let size = model.writing.size else { say("FAIL no size for '\(model.writing.text)'"); continue }
                let estimate = TextRouteEstimate.routedKm(requestedKm: size.totalKm, profile: model.activity.profile.kind)
                say(String(format: "typed '%@' -> %@, requested %.2f km (letters %.0f m), estimate %.2f km", model.writing.text,
                           model.writing.textShape?.path.text ?? "-", size.totalKm, size.letterHeightMeters, estimate))
                await captureBoth(driver, window, "text-e2e-\(code)-\(slug)-write")
                let started = Date()
                if !(await driver.shortcut(["Rotaları Bul", "Find Routes"], fallback: { model.findRoutesFromMenu() },
                                           effect: { model.step == .results })) { say("⌘R not delivered, used the action") }
                guard await driver.waitUntil(90_000, { model.step == .results && model.run.state == .finished }) else {
                    say("FAIL search did not finish (\(model.run.state))"); continue
                }
                say(String(format: "search finished in %.1f s", Date().timeIntervalSince(started)))
                _ = await driver.waitUntil(30_000) { model.browser.scene != nil || (model.run.results?.items.isEmpty ?? true) }
                await driver.pause(2_500)
                let items = model.run.results?.items ?? []
                for item in items {
                    let flagged = item.flaggedLetters.map { String($0.character) }.joined()
                    say(String(format: "route %d score %.0f length %.2f km requested %.2f km flagged '%@'", item.rank, item.score,
                               item.lengthKilometers, item.requestedKm ?? 0, flagged))
                }
                await captureBoth(driver, window, "text-e2e-\(code)-\(slug)-results")
                guard !items.isEmpty else { say("no route to export"); continue }
                if !(await driver.shortcut(["GPX Dışa Aktar…", "Export GPX…"], fallback: { model.presentExport() },
                                           effect: { model.export.isPresented })) { say("⌘E not delivered, used the action") }
                guard await driver.waitUntil(5_000, { window.attachedSheet != nil }) else { say("FAIL export sheet did not open"); continue }
                await driver.pause(500)
                if let save = DebugProbe.exportSave, { save(); return true }(),
                   await driver.waitUntil(8_000, { driver.findSavePanel() != nil }), let panel = driver.findSavePanel() {
                    say("save panel proposes '\(panel.nameFieldStringValue)'")
                    panel.cancel(nil)   // `ok(_:)` on the remote panel crashes the process
                    await driver.pause(500)
                }
                if let item = model.browser.selectedItem, let request = model.run.results?.request,
                   let file = try? model.export.makeFile(item: item, request: request) {
                    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("text-\(code)-\(slug).gpx")
                    try? file.data.write(to: url)
                    say("the save panel was cancelled; wrote the same bytes (makeFile) by hand, name \(file.filename)")
                    say("FILE \(url.path) route points \(item.route.count) length \(String(format: "%.2f", item.lengthKilometers)) km")
                } else {
                    say("FAIL no file")
                }
                model.export.dismiss()
                _ = await driver.waitUntil(5_000) { window.attachedSheet == nil }
                await driver.pause(300)
            }
        }
        say("DONE")
    }
}
#endif
