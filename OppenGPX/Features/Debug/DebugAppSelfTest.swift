#if DEBUG && os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Debug-only: drives the real window with synthetic key and mouse events to check the menu bar, the keyboard shortcuts, the
/// export sheet and the save panel, audits the accessibility tree (VoiceOver labels), and runs the four-province end-to-end export.
/// Scenes: `app-selftest` and `export-e2e`; output lines start with `APPSELFTEST` / `E2E`. Not compiled into Release builds.
@MainActor
extension DebugScenes {
    // MARK: Driver

    @MainActor
    final class Driver {
        let model: AppModel
        var failures = 0
        init(model: AppModel) { self.model = model }

        var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.title == "ÖppenGPX" } }

        func check(_ condition: Bool, _ message: String) {
            report("APPSELFTEST \(condition ? "PASS" : "FAIL") \(message)")
            if !condition { failures += 1 }
        }

        func info(_ message: String) { report("APPSELFTEST INFO \(message)") }

        func pause(_ milliseconds: Int = 250) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

        func waitUntil(_ condition: () -> Bool) async -> Bool { await waitUntil(20_000, condition) }

        func waitUntil(_ timeoutMs: Int, _ condition: () -> Bool) async -> Bool {
            var waited = 0
            while !condition() && waited < timeoutMs { await pause(25); waited += 25 }
            return condition()
        }

        /// ⌥⌘← / ⌥⌘→ as the keyboard sends them (arrow keys carry the numeric-pad and function flags).
        func stepArrow(forward: Bool, to target: NSWindow? = nil) {
            let character = String(UnicodeScalar(UInt16(forward ? NSRightArrowFunctionKey : NSLeftArrowFunctionKey))!)
            key(character, flags: [.command, .option, .numericPad, .function], keyCode: forward ? 124 : 123, to: target)
        }

        /// A key press through the normal application path: the main menu's key equivalents first, then the first responder.
        func key(_ characters: String, ignoring: String? = nil, flags: NSEvent.ModifierFlags = [.command], keyCode: UInt16 = 0, to target: NSWindow? = nil) {
            guard let window = target ?? self.window else { return }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                context: nil, characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
                                                isARepeat: false, keyCode: keyCode) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
        }

        func windowPoint(_ global: CGPoint) -> CGPoint {
            CGPoint(x: global.x, y: (window?.contentView?.bounds.height ?? 0) - global.y)
        }

        func post(_ type: NSEvent.EventType, at global: CGPoint) {
            guard let window else { return }
            if let event = NSEvent.mouseEvent(with: type, location: windowPoint(global), modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                NSApp.postEvent(event, atStart: false)
            }
        }

        func drag(_ points: [CGPoint]) async {
            guard let first = points.first, let last = points.last else { return }
            post(.leftMouseDown, at: first)
            for point in points.dropFirst() { post(.leftMouseDragged, at: point); await pause(8) }
            post(.leftMouseUp, at: last)
            await pause(300)
        }

        /// A freehand loop (a rounded, slightly wobbly heart-ish blob) drawn with the mouse on the real board.
        func drawFreehand() async {
            let board = DebugProbe.board
            let center = CGPoint(x: board.midX, y: board.midY)
            let radius = board.width * 0.30
            let points: [CGPoint] = (0...72).map { index in
                let angle = 2 * Double.pi * Double(index) / 72
                let r = radius * (1 + 0.06 * sin(3 * angle))
                return CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle))
            }
            await drag(points)
        }

        // MARK: Menus

        func menuItems() -> [(path: String, item: NSMenuItem)] {
            var result: [(String, NSMenuItem)] = []
            func walk(_ menu: NSMenu, prefix: String) {
                menu.delegate?.menuNeedsUpdate?(menu)   // what AppKit does when the user opens the menu
                menu.update()
                for item in menu.items where !item.isSeparatorItem {
                    result.append((prefix + item.title, item))
                    if let sub = item.submenu { walk(sub, prefix: prefix + item.title + " > ") }
                }
            }
            if let main = NSApp.mainMenu { walk(main, prefix: "") }
            return result
        }

        func item(titled titles: [String]) -> NSMenuItem? {
            menuItems().first { entry in titles.contains { entry.item.title == $0 } }?.item
        }

        static func keyText(_ item: NSMenuItem) -> String {
            var text = ""
            let mask = item.keyEquivalentModifierMask
            if mask.contains(.control) { text += "⌃" }
            if mask.contains(.option) { text += "⌥" }
            if mask.contains(.shift) { text += "⇧" }
            if mask.contains(.command) { text += "⌘" }
            return item.keyEquivalent.isEmpty ? "" : text + item.keyEquivalent.uppercased()
        }

        /// Presses the shortcut key an item declares (after validating the menus like opening them would). Returns whether the key event
        /// produced `effect`; if not, `fallback` performs the same action from code so a flaky event never aborts the walk-through.
        func shortcut(_ titles: [String], fallback: () -> Void, effect: () -> Bool) async -> Bool {
            await pause(500)
            let item = self.item(titled: titles)
            driver_key: do {
                guard let item, !item.keyEquivalent.isEmpty else { break driver_key }
                key(item.keyEquivalent, flags: item.keyEquivalentModifierMask)
            }
            if await waitUntil(1_500, effect) { return true }
            fallback()
            _ = await waitUntil(5_000, effect)
            return false
        }

        // MARK: Accessibility

        /// Roles that must carry a label for VoiceOver.
        static let labelledRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXSlider", "AXPopUpButton", "AXTextField",
                                                  "AXIncrementor", "AXMenuButton", "AXComboBox", "AXSegmentedControl"]

        struct AXFinding { let role: String; let label: String; let path: String }

        /// The accessibility attribute of an element. SwiftUI's elements answer the old `accessibilityAttributeValue:` API (AX attribute
        /// names such as "AXDescription"); the modern selectors are the fallback.
        static func attribute(_ element: NSObject, _ name: String) -> AnyObject? {
            let legacy = NSSelectorFromString("accessibilityAttributeValue:")
            if element.responds(to: legacy), let value = element.perform(legacy, with: name)?.takeUnretainedValue() { return value }
            let selector = NSSelectorFromString("accessibility" + name.dropFirst(2))
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue()
        }

        static func role(_ element: NSObject) -> String { (attribute(element, "AXRole") as? String) ?? "?" }

        /// Children from every attribute SwiftUI may use (they do not always agree), de-duplicated.
        /// Children through the legacy attribute API (what SwiftUI's accessibility nodes answer reliably), then the view hierarchy.
        static func childElements(_ element: NSObject) -> [NSObject] {
            var result: [NSObject] = []
            for name in ["AXChildren", "AXChildrenInNavigationOrder", "AXVisibleChildren", "AXContents"] {
                for child in (attribute(element, name) as? [Any]) ?? [] {
                    if let object = child as? NSObject, !result.contains(where: { $0 === object }) { result.append(object) }
                }
            }
            if result.isEmpty, let view = element as? NSView { result = view.subviews }
            return result
        }

        func axText(_ element: NSObject) -> String {
            for name in ["AXDescription", "AXTitle", "AXPlaceholderValue", "AXValueDescription", "AXValue", "AXHelp"] {
                if let text = Self.attribute(element, name) as? String, !text.isEmpty { return text }
            }
            if let ui = Self.attribute(element, "AXTitleUIElement") as? NSObject, let text = Self.attribute(ui, "AXValue") as? String, !text.isEmpty { return text }
            return ""
        }

        @discardableResult
        func press(_ element: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard element.responds(to: selector) else { return false }
            _ = element.perform(selector)
            return true
        }

        /// `audit` repeated until the tree stops growing (SwiftUI builds its accessibility tree lazily).
        func settledAudit(_ root: @autoclosure () -> NSObject, name: String) async -> (lines: [String], unlabeled: [AXFinding], controls: Int) {
            (root() as? NSView)?.window?.makeKey()   // SwiftUI materialises its accessibility tree for the key window
            await pause(300)
            var best = audit(root(), name: name)
            var stable = 0
            for _ in 0..<40 {
                await pause(100)
                let next = audit(root(), name: name)
                if next.lines.count > best.lines.count { best = next; stable = 0 } else { stable += 1 }
                if stable >= 6 { break }
            }
            return best
        }

        /// Walks the accessibility tree below `root`: returns every element's role/label line and the labelled-role elements without a label.
        func audit(_ root: NSObject, name: String) -> (lines: [String], unlabeled: [AXFinding], controls: Int) {
            var lines: [String] = []
            var unlabeled: [AXFinding] = []
            var controls = 0
            func children(of element: NSObject) -> [NSObject] { Self.childElements(element) }
            func walk(_ element: NSObject, depth: Int, path: String) {
                guard depth < 60 else { return }
                let role = Self.role(element)
                let text = axText(element)
                let here = path + "/" + role
                if role != "?" || !text.isEmpty { lines.append(String(repeating: "  ", count: min(depth, 20)) + "\(role) '\(text)'") }
                if Self.labelledRoles.contains(role) {
                    controls += 1
                    if text.isEmpty { unlabeled.append(AXFinding(role: role, label: text, path: here)) }
                }
                // Scroll bars and the date/time field's parts are drawn by the system with their own labels.
                if role == "AXScrollBar" || role == "AXDateTimeArea" { return }
                for child in children(of: element) { walk(child, depth: depth + 1, path: here) }
            }
            walk(root, depth: 0, path: name)
            return (lines, unlabeled, controls)
        }

        func findRole(_ role: String, in root: NSObject) -> NSObject? {
            func walk(_ element: NSObject, depth: Int) -> NSObject? {
                guard depth < 60 else { return nil }
                if Self.role(element) == role { return element }
                for child in Self.childElements(element) { if let found = walk(child, depth: depth + 1) { return found } }
                return nil
            }
            return walk(root, depth: 0)
        }

        /// First element in the tree whose role is `role` and whose label equals one of `labels`.
        func find(role: String, labels: [String], in root: NSObject) -> NSObject? {
            (root as? NSView)?.window?.makeKey()
            func children(of element: NSObject) -> [NSObject] { Self.childElements(element) }
            func walk(_ element: NSObject, depth: Int) -> NSObject? {
                guard depth < 60 else { return nil }
                if Self.role(element) == role, labels.contains(axText(element)) { return element }
                for child in children(of: element) { if let found = walk(child, depth: depth + 1) { return found } }
                return nil
            }
            return walk(root, depth: 0)
        }

        // MARK: Screenshots

        func capture(window target: NSWindow, named name: String) {
            guard let view = target.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            target.displayIfNeeded()
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
            try? png.write(to: url)
            report("APPSELFTEST INFO screenshot \(url.path) (\(Int(view.bounds.width))x\(Int(view.bounds.height)) pt)")
        }

        func findSavePanel() -> NSSavePanel? {
            for window in NSApp.windows {
                if let panel = window as? NSSavePanel { return panel }
                var sheet = window.attachedSheet
                while let current = sheet {
                    if let panel = current as? NSSavePanel { return panel }
                    sheet = current.attachedSheet
                }
            }
            return nil
        }
    }

    // MARK: app-selftest

    static func appSelfTest(model: AppModel) async {
        let driver = Driver(model: model)
        let tag = value(after: "-ogpx-debug-shot") ?? "shot.png"
        guard let window = driver.window else { report("APPSELFTEST FAIL no window"); return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await driver.pause(700)
        let check = driver.check, info = driver.info
        let isTurkish = (Locale.current.language.languageCode?.identifier ?? "") == "tr" || model.settings.locale.language.languageCode?.identifier == "tr"
        info("UI language: \(isTurkish ? "tr" : "other") (settings: \(model.settings.language.rawValue))")

        // 1. The menu bar: every custom item with its shortcut and state.
        for entry in driver.menuItems() where entry.item.action != nil || entry.item.submenu == nil {
            info("menu \(entry.path)  [\(Driver.keyText(entry.item))]  \(entry.item.isEnabled ? "enabled" : "disabled")")
        }
        let titlesNew = ["Yeni Çizim", "New Drawing"], titlesFind = ["Rotaları Bul", "Find Routes"], titlesExport = ["GPX Dışa Aktar…", "Export GPX…"]
        let titlesBack = ["Önceki Adım", "Previous Step"], titlesNext = ["Sonraki Adım", "Next Step"]
        let titlesIn = ["Yaklaştır", "Zoom in"], titlesOut = ["Uzaklaştır", "Zoom out"], titlesFit = ["Rotaya sığdır", "Fit route"]
        let titlesAbout = ["ÖppenGPX Hakkında", "About ÖppenGPX"]
        func menu(_ titles: [String]) -> NSMenuItem? { driver.item(titled: titles) }
        func state(_ titles: [String]) -> Bool { menu(titles)?.isEnabled ?? false }
        func dumpStates(_ label: String) {
            let flags = "model: new \(model.canStartNewDrawing) find \(model.canFindRoutesFromMenu) export \(model.canExportRoute) back \(model.canGoBack) next \(model.canGoNext) map \(model.canUseMapCommands) | menu: new \(state(titlesNew)) find \(state(titlesFind)) export \(state(titlesExport)) back \(state(titlesBack)) next \(state(titlesNext)) in \(state(titlesIn))"
            info("states \(label): commands body runs \(DebugProbe.commandsBodyRuns), bridge fires \(DebugProbe.bridgeFires), step \(model.step) selected \(model.selection.selectedCode ?? "nil") | \(flags)")
        }
        /// Presses the key an item declares; if the synthetic key event does not reach the menu, performs the item's action instead and
        /// says so (the menu item itself is then what is verified).
        func trigger(_ titles: [String], _ name: String, effect: () -> Bool) async {
            await driver.pause(500)   // a person needs far longer than SwiftUI to refresh the menu bar after a change
            _ = menu(titles)          // opening the menu validates it, as AppKit does
            driver.key(key(of: titles))
            if await driver.waitUntil(600, effect) { check(true, "\(name): the shortcut key event reached the menu item"); return }
            if let item = menu(titles), let action = item.action {
                info("\(name): the synthetic key event did not trigger it (keyboard layout mapping); performing the menu item instead")
                NSApp.sendAction(action, to: item.target, from: item)
                check(await driver.waitUntil(1_000, effect), "\(name): the menu item's action works")
            } else {
                check(false, "\(name): no menu item")
            }
        }
        func shortcut(_ titles: [String], _ expected: String) -> Bool { menu(titles).map { Driver.keyText($0) == expected } ?? false }
        check(shortcut(titlesNew, "⌘N") && shortcut(titlesFind, "⌘R") && shortcut(titlesExport, "⌘E"), "File > New Drawing is ⌘N, Route > Find Routes ⌘R, Export GPX ⌘E (\(menu(titlesNew).map(Driver.keyText) ?? "-"), \(menu(titlesFind).map(Driver.keyText) ?? "-"), \(menu(titlesExport).map(Driver.keyText) ?? "-"))")
        // Symbol keys are mapped to the keyboard layout by macOS itself (on a Turkish keyboard ⌘[ is ⌘Ğ): check that every item has a
        // ⌘ shortcut and press the key each item declares.
        func key(of titles: [String]) -> String { menu(titles)?.keyEquivalent ?? "" }
        func commandOnly(_ titles: [String]) -> Bool { menu(titles).map { $0.keyEquivalentModifierMask == .command && !$0.keyEquivalent.isEmpty } ?? false }
        check(commandOnly(titlesBack) && commandOnly(titlesNext), "Previous/Next Step have ⌘ shortcuts (\(menu(titlesBack).map(Driver.keyText) ?? "-"), \(menu(titlesNext).map(Driver.keyText) ?? "-") on this keyboard layout)")
        check(commandOnly(titlesIn) && commandOnly(titlesOut) && shortcut(titlesFit, "⌘0"), "zoom in, zoom out and fit route have ⌘ shortcuts (\(menu(titlesIn).map(Driver.keyText) ?? "-"), \(menu(titlesOut).map(Driver.keyText) ?? "-"), \(menu(titlesFit).map(Driver.keyText) ?? "-") on this keyboard layout)")
        check(menu(titlesAbout) != nil, "the app menu has the About item")
        let settingsItem = driver.menuItems().first { ["Ayarlar…", "Settings…"].contains($0.item.title) }?.item
        check(settingsItem != nil && settingsItem?.keyEquivalentModifierMask == .command && !(settingsItem?.keyEquivalent.isEmpty ?? true), "the app menu has Settings… with a ⌘ shortcut (\(settingsItem.map(Driver.keyText) ?? "nil"))")
        check(driver.menuItems().filter { $0.path.hasPrefix("Yardım >") || $0.path.hasPrefix("Help >") }.allSatisfy { !$0.item.title.contains("ÖppenGPX") }, "no dead 'ÖppenGPX Yardım' item (there is no help book)")
        let undoItem = driver.menuItems().first { $0.item.action.map(NSStringFromSelector) == "undo:" }?.item
        let redoItem = driver.menuItems().first { $0.item.action.map(NSStringFromSelector) == "redo:" }?.item
        check(undoItem?.keyEquivalent == "z" && undoItem?.keyEquivalentModifierMask == .command && redoItem?.keyEquivalent == "z" && redoItem?.keyEquivalentModifierMask == [.command, .shift],
              "Edit > Undo is ⌘Z and Redo ⇧⌘Z")

        // 2. Province step.
        model.selection.select(nil)
        await driver.pause(500)
        check(model.step == .province, "start on the province step")
        check(state(titlesNew) && !state(titlesBack) && !state(titlesNext) && !state(titlesFind) && !state(titlesExport), "province step without a province: only New Drawing is enabled")
        let provinceAudit = await driver.settledAudit(window.contentView ?? NSView(), name: "province")
        dumpStates("province, nothing chosen")
        model.selection.select("TR-39")
        await driver.pause(500)
        dumpStates("province TR-39 chosen")
        info("menu delegates: \(NSApp.mainMenu?.items.map { "\($0.title):\($0.submenu?.delegate.map { String(describing: type(of: $0)) } ?? "nil")" } ?? [])")
        do {
            // The window loses key status when the app is launched from a script; SwiftUI refreshes menu states for the key window.
            let t0 = Date()
            var sawKey = false
            let became = await driver.waitUntil(8_000) {
                window.makeKey()
                if window.isKeyWindow { sawKey = true }
                return state(titlesNext)
            }
            info("Next Step enabled in the menu: \(became) after \(Int(Date().timeIntervalSince(t0) * 1000)) ms (window was key: \(sawKey), key now: \(window.isKeyWindow))")
        }
        check(state(titlesNext), "a selected province enables Next Step")
        await trigger(titlesNext, "Next Step") { model.step == .draw }

        // ⌥⌘← / ⌥⌘→ (the second shortcut of Previous / Next Step): real key events in the real window, no fallback.
        await driver.pause(500)
        window.makeKey()
        driver.stepArrow(forward: false)
        check(await driver.waitUntil(1_500) { model.step == .province }, "⌥⌘← goes to the previous step")
        await driver.pause(500)
        driver.stepArrow(forward: true)
        check(await driver.waitUntil(1_500) { model.step == .draw }, "⌥⌘→ goes to the next step")
        await driver.pause(300)
        driver.stepArrow(forward: true)
        await driver.pause(700)
        check(model.step == .draw && model.run.state == .idle, "⌥⌘→ does nothing where Next Step is disabled (empty drawing)")
        model.go(to: .province)
        model.selection.select(nil)
        await driver.pause(500)
        driver.stepArrow(forward: true)
        await driver.pause(700)
        check(model.step == .province, "⌥⌘→ does nothing without a province")
        model.selection.select("TR-39")
        await driver.pause(500)
        driver.stepArrow(forward: true)
        check(await driver.waitUntil(1_500) { model.step == .draw }, "⌥⌘→ works again with a province")

        // 3. Draw step: draw with the mouse, then ⌘N / ⌘Z / ⌘R.
        await driver.pause(500)
        await driver.drawFreehand()
        info("after the freehand drag: step \(model.step), board \(DebugProbe.board), strokes \(model.drawing.strokes.count), points \(model.drawing.strokes.first?.count ?? 0), error \(String(describing: model.drawing.validationError)), canFind \(model.canFindRoutes)")
        check(model.drawing.strokes.count == 1 && model.canFindRoutes, "a freehand stroke makes the drawing valid")
        check(state(titlesFind) && state(titlesBack) && !state(titlesExport), "draw step with a valid drawing: Find Routes enabled, Export disabled")
        let drawAudit = await driver.settledAudit(window.contentView ?? NSView(), name: "draw")
        dumpStates("draw, valid drawing")
        await trigger(titlesNew, "New Drawing") { model.drawing.strokes.isEmpty }
        check(model.step == .draw, "⌘N stays on (or returns to) the drawing step")
        check(!state(titlesFind), "Find Routes is disabled with an empty drawing")
        driver.key("z")
        check(await driver.waitUntil { model.drawing.strokes.count == 1 }, "⌘Z after ⌘N brings the drawing back")
        model.activity = .running
        model.sizeKm = 5
        await trigger(titlesFind, "Find Routes") { model.step == .results }
        check(await driver.waitUntil(30_000) { model.run.state == .finished }, "the search finishes (\(model.run.state))")
        check(await driver.waitUntil { model.browser.scene != nil }, "the map scene is ready")
        await driver.pause(500)
        check(!(model.run.results?.items.isEmpty ?? true), "results exist (\(model.run.results?.items.count ?? 0) routes)")
        check(state(titlesExport) && state(titlesIn) && state(titlesOut) && state(titlesFit) && state(titlesBack) && !state(titlesFind), "results: Export GPX, zoom items and Previous Step enabled, Find Routes disabled")

        // 4. Map commands: zoom in/out change the scale, fit returns to the fitted camera.
        dumpStates("results")
        let scale0 = model.browser.camera.scale
        await trigger(titlesIn, "Zoom in") { model.browser.camera.scale > scale0 * 1.2 }
        let scale1 = model.browser.camera.scale
        await trigger(titlesOut, "Zoom out") { model.browser.camera.scale < scale1 / 1.2 }
        model.browser.zoomIn()
        await driver.pause(200)
        let zoomed = model.browser.camera.scale
        await trigger(titlesFit, "Fit route") { abs(model.browser.camera.scale - scale0) / scale0 < 0.02 && zoomed > scale0 * 1.2 }
        let resultsAudit = await driver.settledAudit(window.contentView ?? NSView(), name: "results")
        driver.capture(window: window, named: "app-results-" + tag)

        // 5. Export sheet.
        driver.key(key(of: titlesExport))
        check(await driver.waitUntil { model.export.isPresented }, "⌘E opens the export sheet")
        await driver.pause(700)
        check(window.attachedSheet != nil, "the sheet is attached to the window")
        check(!state(titlesExport), "Export GPX is disabled while the sheet is open")
        guard let sheet = window.attachedSheet else { report(driver.failures == 0 ? "APPSELFTEST ALL PASSED" : "APPSELFTEST \(driver.failures) FAILURE(S)"); return }
        driver.capture(window: sheet, named: "app-export-sheet-" + tag)
        let sheetAudit = await driver.settledAudit(sheet.contentView ?? NSView(), name: "export-sheet")
        check(DebugProbe.exportSave != nil, "the export sheet is on screen and wired for the save test")
        // Nothing may move the wizard or clear the drawing underneath the open sheet.
        check(!state(titlesBack) && !state(titlesNext) && !state(titlesNew), "with the sheet open: Previous/Next Step and New Drawing are disabled (back \(state(titlesBack)), next \(state(titlesNext)), new \(state(titlesNew)))")
        let strokesUnderSheet = model.drawing.strokes.count
        for (name, titles) in [("Previous Step", titlesBack), ("New Drawing", titlesNew)] {
            if let item = menu(titles) { driver.key(item.keyEquivalent, flags: item.keyEquivalentModifierMask, to: sheet) }
            await driver.pause(700)
            check(model.step == .results && model.export.isPresented && model.drawing.strokes.count == strokesUnderSheet, "the \(name) key does nothing under the sheet (step \(model.step), strokes \(model.drawing.strokes.count))")
        }
        driver.stepArrow(forward: false, to: sheet)
        await driver.pause(700)
        check(model.step == .results && model.export.isPresented, "⌥⌘← does nothing under the sheet (step \(model.step))")
        // 6. The real save panel: run the Save… action, inspect the panel.
        if let save = DebugProbe.exportSave {
            save()
            let appeared = await driver.waitUntil(8_000) { driver.findSavePanel() != nil }
            check(appeared, "the system save panel appears")
            if let panel = driver.findSavePanel() {
                info("save panel: name '\(panel.nameFieldStringValue)', allowed types \(panel.allowedContentTypes.map(\.identifier)), class \(type(of: panel))")
                let expected = model.run.results.map { (model.export.fileName(request: $0.request) as NSString).deletingPathExtension } ?? "-"
                check(panel.nameFieldStringValue.hasPrefix(expected) && panel.allowedContentTypes.contains { $0.identifier == "com.topografix.gpx" },
                      "the panel proposes OppenGPX-<Province>-<date> as GPX (\(panel.nameFieldStringValue), expected \(expected))")
                // `NSSavePanel.ok(_:)` on the remote panel crashes the process (tried: exit 139), so the panel is cancelled: choosing a
                // folder, writing the file and "Show in Finder" are on the manual-check list.
                panel.cancel(nil)
                await driver.pause(800)
                info("after Cancel the panel is still reachable as attached sheet: \(driver.findSavePanel() != nil) (the remote panel object can outlive its dismissal)")
                check(model.export.lastSavedURL == nil && model.export.lastErrorDetail == nil, "cancelling the panel is neither a save nor an error")
            }
        }
        // The "saved" state of the sheet (Finder button, help text) for the screenshots. SIMULATED: the state is set from code after
        // writing the same bytes by hand; the panel itself was not completed.
        if let item = model.browser.selectedItem, let request = model.run.results?.request,
           let file = try? model.export.makeFile(item: item, request: request) {
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(file.filename)
            try? file.data.write(to: url)
            model.export.didSave(to: url)
            await driver.pause(600)
            driver.capture(window: sheet, named: "app-export-saved-simulated-" + tag)
            model.export.startAnother()
            await driver.pause(300)
        }
        // The "save failed" state, also SIMULATED (the error is made in code).
        model.export.didFail(CocoaError(.fileWriteOutOfSpace))
        await driver.pause(600)
        check(model.export.lastFailureReason == .diskFull, "a simulated full disk is reported as such")
        driver.capture(window: sheet, named: "app-export-failed-simulated-" + tag)
        model.export.startAnother()
        await driver.pause(300)
        model.export.dismiss()
        await driver.pause(500)
        check(window.attachedSheet == nil, "the sheet closes")

        // 7. Settings and About windows.
        let windowsBefore = Set(NSApp.windows.map(ObjectIdentifier.init))
        driver.key(settingsItem?.keyEquivalent ?? ",")
        let settingsOpened = await driver.waitUntil(5_000) { NSApp.windows.contains { $0.isVisible && !windowsBefore.contains(ObjectIdentifier($0)) } }
        check(settingsOpened, "the Settings shortcut opens a window")
        await driver.pause(600)
        var settingsAudit: (lines: [String], unlabeled: [Driver.AXFinding], controls: Int)?
        if let settingsWindow = NSApp.windows.first(where: { $0.isVisible && !windowsBefore.contains(ObjectIdentifier($0)) }) {
            info("settings window title '\(settingsWindow.title)'")
            driver.capture(window: settingsWindow, named: "app-settings-" + tag)
            settingsAudit = await driver.settledAudit(settingsWindow.contentView ?? NSView(), name: "settings")
            if let incrementor = driver.findRole("AXIncrementor", in: settingsWindow.contentView ?? NSView()) {
                let names = (incrementor.perform(NSSelectorFromString("accessibilityAttributeNames"))?.takeUnretainedValue() as? [String]) ?? []
                info("probe AXIncrementor attribute names: " + names.joined(separator: ","))
                for name in ["AXDescription", "AXTitle", "AXLabel", "AXValue", "AXTitleUIElement", "AXLinkedUIElements", "AXHelp", "AXIdentifier"] {
                    info("probe AXIncrementor \(name) = \(Driver.attribute(incrementor, name).map { String(describing: $0).replacingOccurrences(of: "\n", with: " ").prefix(120) } ?? "nil")")
                }
                if let parent = Driver.attribute(incrementor, "AXParent") as? NSObject {
                    info("probe parent children: " + Driver.childElements(parent).prefix(8).map { "\(Driver.role($0)) '\(driver.axText($0))'" }.joined(separator: " | "))
                }
            }
            settingsWindow.close()
        }
        if let aboutItem = menu(titlesAbout), let action = aboutItem.action {
            NSApp.sendAction(action, to: aboutItem.target, from: aboutItem)
        }
        func isAbout(_ window: NSWindow) -> Bool { window.isVisible && window !== driver.window && (window.title == "ÖppenGPX Hakkında" || window.title == "About ÖppenGPX" || window.title == "ÖppenGPX") && !windowsBefore.contains(ObjectIdentifier(window)) }
        let aboutOpened = await driver.waitUntil(5_000) { NSApp.windows.contains(where: isAbout) }
        check(aboutOpened, "the About item opens the About window")
        await driver.pause(600)
        var aboutAudit: (lines: [String], unlabeled: [Driver.AXFinding], controls: Int)?
        if let aboutWindow = NSApp.windows.first(where: isAbout) {
            info("about window title '\(aboutWindow.title)'")
            driver.capture(window: aboutWindow, named: "app-about-" + tag)
            aboutAudit = await driver.settledAudit(aboutWindow.contentView ?? NSView(), name: "about")
            aboutWindow.close()
        }
        window.makeKeyAndOrderFront(nil)

        // 8. In-app language switch: the custom menu items follow at once.
        let before = menu(titlesNew)?.title ?? ""
        model.settings.language = isTurkish ? .english : .turkish
        await driver.pause(800)
        let after = driver.menuItems().first { $0.item.keyEquivalent == "n" && $0.item.keyEquivalentModifierMask == .command }?.item.title ?? ""
        check(after != before && !after.isEmpty, "switching the language in the settings re-titles the menu items ('\(before)' -> '\(after)')")
        driver.capture(window: window, named: "app-results-switched-" + tag)
        model.settings.language = .system
        await driver.pause(500)

        // 9. Accessibility audit result.
        var totalControls = 0, totalUnlabeled = 0
        var dump: [String] = []
        for (name, audit) in [("province step", provinceAudit), ("draw step", drawAudit), ("results step", resultsAudit), ("export sheet", sheetAudit)] + [("settings window", settingsAudit), ("about window", aboutAudit)].compactMap({ pair in pair.1.map { (pair.0, $0) } }) {
            totalControls += audit.controls
            totalUnlabeled += audit.unlabeled.count
            info("accessibility \(name): \(audit.controls) controls, \(audit.unlabeled.count) without a label \(audit.unlabeled.map { $0.role + " @ " + $0.path })")
            dump.append("=== \(name) ===")
            dump.append(contentsOf: audit.lines)
        }
        // Informational only: SwiftUI exposes its accessibility tree to in-process queries partially and differently from run to run (buttons whose
        // label is a child text read as unlabeled here); the label rules are enforced by the source scan in AppFeatureTests and checked by hand with VoiceOver.
        info("in-process accessibility probe reached \(totalControls) controls, \(totalUnlabeled) read as unlabeled by this probe (not conclusive)")
        let dumpURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("app-accessibility-" + tag.replacingOccurrences(of: ".png", with: ".txt"))
        try? dump.joined(separator: "\n").write(to: dumpURL, atomically: true, encoding: .utf8)
        info("accessibility tree dump: \(dumpURL.path)")
        info("Reduce Motion currently \(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "ON" : "off") (cannot be flipped from code: see the manual checks)")
        report(driver.failures == 0 ? "APPSELFTEST ALL PASSED" : "APPSELFTEST \(driver.failures) FAILURE(S)")
    }

    // MARK: End to end: draw -> results -> export

    /// For one province: choose it, draw a freehand loop with the mouse, find routes with ⌘R, look at the results, open the real
    /// save panel for the best route (it cannot be completed from code, so it is cancelled and the same bytes are written by
    /// hand), and report what was seen.
    static func endToEnd(model: AppModel, codes: [(code: String, km: Double, activity: RoutingActivity, template: ShapeTemplate?)]) async {
        let driver = Driver(model: model)
        let tag = value(after: "-ogpx-debug-shot") ?? "e2e"
        guard let window = driver.window else { report("E2E FAIL no window"); return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await driver.pause(700)
        func say(_ line: String) { report("E2E \(line)") }
        let titlesNew = ["Yeni Çizim", "New Drawing"], titlesNext = ["Sonraki Adım", "Next Step"], titlesFind = ["Rotaları Bul", "Find Routes"]
        let titlesExport = ["GPX Dışa Aktar…", "Export GPX…"]
        var exported = Set<String>()
        for (attempt, entry) in codes.enumerated() {
            let (code, km, activity, template) = entry
            if exported.contains(code) { continue }   // a later entry is only a fallback for a province that gave no route
            say("=== \(code) ===")
            if !(await driver.shortcut(titlesNew, fallback: { model.newDrawing() }, effect: { model.drawing.strokes.isEmpty })) { say("\(code): New Drawing shortcut key not delivered, used the action") }
            model.go(to: .province)
            model.selection.select(code)
            if !(await driver.shortcut(titlesNext, fallback: { model.next() }, effect: { model.step == .draw })) { say("\(code): Next Step shortcut key not delivered, used the action") }
            guard model.step == .draw else { say("\(code) FAIL: no drawing step"); continue }
            await driver.pause(600)
            model.activity = activity
            model.sizeKm = km
            if let template { model.drawing.applyTemplate(template) } else { await driver.drawFreehand() }
            say("\(code): drawing (\(template.map { "template \($0.rawValue) picked in the template bar" } ?? "freehand loop drawn with the mouse")) valid=\(model.canFindRoutes) strokes=\(model.drawing.strokes.count) size=\(km) km activity=\(activity.rawValue)")
            let started = Date()
            if !(await driver.shortcut(titlesFind, fallback: { model.findRoutesFromMenu() }, effect: { model.step == .results })) { say("\(code): Find Routes shortcut key not delivered, used the action") }
            guard await driver.waitUntil(60_000, { model.step == .results && model.run.state == .finished }) else { say("\(code) FAIL: search did not finish (\(model.run.state))"); continue }
            say("\(code): search finished in \(String(format: "%.1f", Date().timeIntervalSince(started))) s, status '\(String(describing: model.run.results?.status))'")
            _ = await driver.waitUntil(20_000) { model.browser.scene != nil || (model.run.results?.items.isEmpty ?? true) }
            await driver.pause(1_500)
            let items = model.run.results?.items ?? []
            for item in items {
                say("\(code): route \(item.rank) band \(item.band.map { String(describing: $0) } ?? "none") score \(Int(item.score.rounded())) length \(String(format: "%.2f", item.lengthKilometers)) km mean deviation \(Int(item.components.meanDeviationMeters.rounded())) m")
            }
            driver.capture(window: window, named: "export-e2e-\(code)-attempt\(attempt + 1)-results-\(tag).png")
            guard !items.isEmpty else { say("\(code): no route to export (status shown on screen)"); continue }
            if !(await driver.shortcut(titlesExport, fallback: { model.presentExport() }, effect: { model.export.isPresented })) { say("\(code): Export GPX shortcut key not delivered, used the action") }
            guard await driver.waitUntil({ window.attachedSheet != nil }) else { say("\(code) FAIL: export sheet did not open"); continue }
            await driver.pause(500)
            if let sheet = window.attachedSheet { driver.capture(window: sheet, named: "export-e2e-\(code)-attempt\(attempt + 1)-sheet-\(tag).png") }
            if let save = DebugProbe.exportSave, { save(); return true }(),
               await driver.waitUntil(8_000, { driver.findSavePanel() != nil }), let panel = driver.findSavePanel() {
                say("\(code): save panel proposes '\(panel.nameFieldStringValue)'")
                panel.cancel(nil)   // `ok(_:)` on the remote panel crashes the process
                await driver.pause(500)
            }
            if let item = model.browser.selectedItem, let request = model.run.results?.request,
               let file = try? model.export.makeFile(item: item, request: request) {
                let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(file.filename)
                try? file.data.write(to: url)
                say("\(code): the save panel was cancelled; wrote the same bytes (makeFile) into the container by hand: NOT written through the panel")
                say("\(code): FILE \(url.path)")
                exported.insert(code)
            } else {
                say("\(code) FAIL: no file")
            }
            model.export.dismiss()
            _ = await driver.waitUntil { window.attachedSheet == nil }
            await driver.pause(300)
        }
        say("DONE")
    }
}
#endif
