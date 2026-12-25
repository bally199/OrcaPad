// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import UIKit
import XCTest

/// The core loop on a simulator, in the orientation the device is used in:
/// printer, model, a setting, slice, preview. Every stop leaves a screenshot
/// in $SHOTS_DIR (sim-screenshots.sh).
@MainActor
final class WorkflowTests: XCTestCase {
    private var app: XCUIApplication!
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
    }

    // MARK: Tests

    func testPages() {
        launch(tab: "home")
        XCTAssertTrue(app.buttons["tab.home"].waitForExistence(timeout: 60))
        settle(6)
        shot("home")
        for tab in ["prepare", "preview", "device"] {
            app.buttons["tab.\(tab)"].tap()
            settle(3)
            shot(tab)
        }
        app.buttons["menu.file"].tap()
        settle(1)
        shot("file-menu")
        XCTAssertTrue(app.buttons["Open project…"].exists)
    }

    func testPagesUpright() throws {
        try XCTSkipUnless(isPad, "the iPhone is always upright")
        XCUIDevice.shared.orientation = .portrait
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        settle(6)
        shot("prepare-portrait")
    }

    func testSliceUsesTheTypedValue() {
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))

        // Printer.
        waitUntilEnabled(combo, 60)
        choosePrinter("Artillery Sidewinder X1 0.4 nozzle")

        // Model.
        addCube()
        settle(3)
        shot("prepare-cube")

        // A value typed into a field, with no Return: slicing must use it.
        if !isPad { swipePanelUp() }
        let layerHeight = app.textFields["setting.layer_height"]
        XCTAssertTrue(layerHeight.waitForExistence(timeout: 20))
        replaceText(layerHeight, with: "0.28")
        settle(1)
        shot("setting-typed")
        XCTAssertEqual(layerHeight.value as? String, "0.28")
        XCTAssertTrue(layerHeight.isHittable, "the keyboard covers the field being edited")
        let slice = app.buttons["action.slice"]
        waitUntilEnabled(slice, 20)
        slice.tap()
        let print = app.buttons["action.print"]
        XCTAssertTrue(print.waitForExistence(timeout: 240))
        waitUntilEnabled(print, 240)
        settle(4)
        shot("preview-cube")
        // A 30 mm cube (a tenth of the bed) at 0.28 mm is about 107 layers;
        // the preset's 0.2 mm would be 150.
        let layers = app.descendants(matching: .any).matching(
            NSPredicate(format: "label MATCHES '1[01][0-9] · (29|30)\\\\.[0-9]+.*'"))
        XCTAssertGreaterThan(layers.count, 0, "the slice did not use the typed layer height")

        // Change a setting: the G-code no longer matches, Print goes away.
        // (The field must not have kept the focus: it starts afresh.)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the field kept the focus")
        app.buttons["tab.prepare"].tap()
        XCTAssertTrue(layerHeight.waitForExistence(timeout: 20))
        let start = Date()
        replaceText(layerHeight, with: "0.24\n")
        // Each step waits a minute for an app whose animations never end.
        XCTAssertLessThan(Date().timeIntervalSince(start), 45, "the app does not come to rest")
        settle(2)
        shot("prepare-changed")
        XCTAssertEqual(layerHeight.value as? String, "0.24")
        if isPad {
            expectation(for: NSPredicate(format: "isEnabled == false"), evaluatedWith: print)
        } else {
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: print)
        }
        waitForExpectations(timeout: 20)
    }

    /// A misspelt SF Symbol draws nothing and says nothing. The script lists
    /// every dotted name in the client's sources.
    func testIconsExist() throws {
        let directory = try XCTUnwrap(ProcessInfo.processInfo.environment["SHOTS_DIR"])
        let list = try String(contentsOfFile: directory + "/symbols.txt", encoding: .utf8)
        let missing = list.split(separator: "\n").map(String.init)
            .filter { UIImage(systemName: $0) == nil }
        XCTAssertEqual(missing, [], "no such SF Symbol")
    }

    func testObjectMenus() {
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        waitUntilEnabled(combo, 60)
        addCube()
        settle(3)

        // Long press on the model: the menu, and a prompt that opens.
        canvasCentre.press(forDuration: 1.2)
        let clone = app.buttons["Clone…"]
        XCTAssertTrue(clone.waitForExistence(timeout: 10))
        shot("context-menu")
        clone.tap()
        XCTAssertTrue(app.alerts["Clone object"].waitForExistence(timeout: 10))
        app.alerts.buttons["Cancel"].tap()

        // Process ▸ Objects.
        if !isPad { swipePanelUp() }
        app.buttons["Objects"].firstMatch.tap()
        settle(2)
        shot("objects")
        XCTAssertTrue(app.buttons["Add setting"].waitForExistence(timeout: 20))
    }

    /// Calibration ▸ Pressure advance ▸ PA Pattern: a refused value, then
    /// the test on the plate and its slice.
    func testCalibration() {
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        waitUntilEnabled(combo, 60)
        choosePrinter("Flashforge Creator 5 Pro 0.4 nozzle")
        openCalibration("Temperature")
        shot("calibration-temperature")
        app.buttons["Cancel"].firstMatch.tap()
        settle(1)
        openCalibration("Pressure advance")
        app.buttons["PA Pattern"].tap()
        settle(1)
        shot("calibration-pa")
        let end = app.textFields["calibration.end"]
        XCTAssertEqual(end.value as? String, "0.08")
        replaceText(end, with: "0")
        app.buttons["calibration.ok"].tap()
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'valid values'")).firstMatch
                .waitForExistence(timeout: 10), "an impossible range was accepted")
        shot("calibration-refused")
        replaceText(end, with: "0.06")
        app.buttons["calibration.ok"].tap()
        let slice = app.buttons["action.slice"]
        waitUntilEnabled(slice, 30)
        settle(3)
        shot("calibration-plate")
        slice.tap()
        let print = app.buttons["action.print"]
        XCTAssertTrue(print.waitForExistence(timeout: 240))
        waitUntilEnabled(print, 240)
        settle(4)
        shot("calibration-preview")
    }

    /// Every page in the light theme.
    func testLightTheme() {
        launch(tab: "home", arguments: ["-app.theme", "Light"])
        XCTAssertTrue(app.buttons["tab.home"].waitForExistence(timeout: 60))
        settle(4)
        shot("light-home")
        app.buttons["tab.prepare"].tap()
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        waitUntilEnabled(combo, 60)
        choosePrinter("Artillery Sidewinder X1 0.4 nozzle")
        addCube()
        settle(3)
        shot("light-prepare")
        let slice = app.buttons["action.slice"]
        waitUntilEnabled(slice, 20)
        slice.tap()
        let print = app.buttons["action.print"]
        XCTAssertTrue(print.waitForExistence(timeout: 240))
        waitUntilEnabled(print, 240)
        settle(4)
        shot("light-preview")
        app.buttons["tab.device"].tap()
        settle(2)
        shot("light-device")
    }

    /// A STEP file opened from outside: desktop's question, then the parts.
    func testStepImport() throws {
        let directory = try XCTUnwrap(ProcessInfo.processInfo.environment["SHOTS_DIR"])
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        waitUntilEnabled(combo, 60)
        choosePrinter("Artillery Sidewinder X1 0.4 nozzle")
        app.open(URL(fileURLWithPath: directory + "/box-and-cylinder.step"))
        let ok = app.buttons["step.ok"]
        XCTAssertTrue(ok.waitForExistence(timeout: 30), "no STEP question")
        settle(1)
        shot("step-dialog")
        ok.tap()
        waitUntilEnabled(app.buttons["action.slice"], 60)
        settle(3)
        shot("step-plate")
    }

    /// A Bambu Lab printer in LAN mode, from adding it to a started print.
    /// The printer is test_bambu.py, started by sim-screenshots.sh.
    func testBambu() {
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        waitUntilEnabled(combo, 60)
        choosePrinter("Bambu Lab P1S 0.4 nozzle")
        addCube()
        app.buttons["tab.device"].tap()
        let add = app.buttons["Add printer"].exists ? app.buttons["Add printer"] : app.buttons["Add printer…"]
        if add.waitForExistence(timeout: 10) {
            add.tap()
        } else {
            app.buttons["Printers"].tap()
            app.buttons["Add printer…"].tap()
        }
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 20))
        name.tap()
        name.typeText("Workshop P1S")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Host type'")).firstMatch.tap()
        app.buttons["Bambu Lab (LAN mode)"].tap()
        let address = app.textFields["bambu.address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        address.typeText("127.0.0.1")
        app.secureTextFields["bambu.code"].tap()
        app.secureTextFields["bambu.code"].typeText("12345678")
        shot("bambu-editor")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["P1S"].waitForExistence(timeout: 60), "no answer from the printer")
        settle(1)
        shot("bambu-status")
        app.buttons["tab.prepare"].tap()
        let slice = app.buttons["action.slice"]
        waitUntilEnabled(slice, 30)
        slice.tap()
        let print = app.buttons["action.print"]
        XCTAssertTrue(print.waitForExistence(timeout: 240))
        waitUntilEnabled(print, 240)
        print.tap()
        let send = app.buttons["bambu.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 30))
        settle(3)
        shot("bambu-send")
        // The plate's filament and the tray it is printed from.
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS '1 · '")).firstMatch.exists,
            "no filament to choose a tray for")
        waitUntilEnabled(send, 30)
        send.tap()
        XCTAssertTrue(
            app.staticTexts["Uploaded; the print is starting."].waitForExistence(timeout: 240),
            "the print was not started")
        shot("bambu-sent")
    }

    private func openCalibration(_ name: String) {
        if isPad {
            app.buttons["menu.calibration"].tap()
        } else {
            app.buttons["menu.file"].tap()
            app.buttons["Calibration"].tap()
        }
        let entry = app.buttons[name]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        XCTAssertTrue(app.buttons["calibration.ok"].waitForExistence(timeout: 20))
        settle(1)
    }

    /// A plugin from its project page to its own page in the Device tab, with
    /// a simulated printer: PLUGIN_LINK names the project (default: the
    /// FlashForge Device Tab, which is not part of this repository).
    func testPlugin() throws {
        let printer = try SimulatedCreator()
        defer { printer.stop() }
        launch(tab: "prepare")
        XCTAssertTrue(combo.waitForExistence(timeout: 60))
        waitUntilEnabled(combo, 60)
        choosePrinter("Flashforge Creator 5 Pro 0.4 nozzle")

        app.buttons["menu.file"].tap()
        app.buttons["Plugins…"].tap()
        app.buttons["Install from link…"].tap()
        let link = app.alerts.textFields.firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.typeText("https://github.com/UshMask/flashforge-device-tab")
        app.alerts.buttons["Install"].tap()
        let allow = app.alerts.buttons["Allow"]
        XCTAssertTrue(allow.waitForExistence(timeout: 90), "no permission question")
        shot("plugin-permission")
        allow.tap()
        XCTAssertTrue(app.buttons["plugin.run"].waitForExistence(timeout: 60), "the plugin does not run")
        settle(1)
        shot("plugin-details")
        app.navigationBars.buttons.firstMatch.tap()
        settle(1)
        app.buttons["Done"].tap()
        app.buttons["tab.device"].tap()
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 30))
        settle(8)
        shot("plugin-setup")
        dump(page, "plugin-setup")
        try setUpPrinter(in: page)
        settle(8)
        shot("plugin-monitor")
        dump(page, "plugin-monitor")
        XCTAssertTrue(printer.wasAsked, "the plugin never reached the printer")
        XCTAssertTrue(
            page.buttons["Benchy.gcode"].waitForExistence(timeout: 30), "no live status")
    }

    private func setUpPrinter(in page: XCUIElement) throws {
        // The plugin's own wizard: tab placement first, then the printer.
        let next = page.buttons["Next"]
        XCTAssertTrue(next.waitForExistence(timeout: 10), "no setup wizard")
        next.tap()
        let manual = page.buttons["Enter IP manually"]
        XCTAssertTrue(manual.waitForExistence(timeout: 20), "no way to type the address")
        manual.tap()
        settle(1)
        for (label, text) in [("address", "127.0.0.1"), ("CheckCode", "code"), ("erial number", "SN-C5P")] {
            let match = NSPredicate(format: "label CONTAINS[c] %@ OR placeholderValue CONTAINS[c] %@", label, label)
            var field = page.textFields.matching(match).firstMatch
            if !field.exists { field = page.secureTextFields.matching(match).firstMatch }
            XCTAssertTrue(field.waitForExistence(timeout: 10), "no field for \(label)")
            field.tap()
            settle(1)
            field.typeText(text)
        }
        shot("plugin-setup-filled")
        let save = page.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Save' OR label BEGINSWITH 'Connect'"))
        XCTAssertTrue(save.firstMatch.waitForExistence(timeout: 5))
        save.firstMatch.tap()
    }

    private func dump(_ element: XCUIElement, _ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["SHOTS_DIR"] else { return }
        do {
            try element.debugDescription.write(
                toFile: directory + "/\(isPad ? "ipad" : "iphone")-\(name).txt", atomically: true, encoding: .utf8)
        } catch {
            XCTFail("dump \(name): \(error)")
        }
    }

    // MARK: Steps

    private var combo: XCUIElement { app.buttons["combo.machine"] }

    private func launch(tab: String, arguments: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = ["-tips.enabled", "NO", "-orcapad.initialTab", tab, "-debug.animations", "YES"] + arguments
        app.launch()
    }

    private func choosePrinter(_ name: String) {
        combo.tap()
        let search = app.textFields["presets.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText(name.replacingOccurrences(of: " nozzle", with: ""))
        let printer = app.buttons[name].firstMatch
        XCTAssertTrue(printer.waitForExistence(timeout: 10))
        printer.tap()
        expectation(for: NSPredicate(format: "label CONTAINS %@", name), evaluatedWith: combo)
        waitForExpectations(timeout: 60)
    }

    private func addCube() {
        let toolbarAdd = app.buttons["Add"].firstMatch
        XCTAssertTrue(toolbarAdd.waitForExistence(timeout: 20))
        toolbarAdd.tap()
        let shapes = app.buttons["Add shape"]
        XCTAssertTrue(shapes.waitForExistence(timeout: 10))
        shapes.tap()
        let cube = app.buttons["Cube"]
        XCTAssertTrue(cube.waitForExistence(timeout: 10))
        cube.tap()
        // Arrange needs an object: it enables once the cube is there.
        waitUntilEnabled(app.buttons["Arrange"].firstMatch, 30)
    }

    /// Middle of the 3D canvas, where the bed's centre is.
    private var canvasCentre: XCUICoordinate {
        let window = app.windows.firstMatch
        let size = window.frame.size
        let point = isPad
            ? CGVector(dx: 350 + (size.width - 350) / 2, dy: size.height / 2 + 24)
            : CGVector(dx: size.width / 2, dy: 110 + (size.height - 144) * 0.55 / 2)
        return window.coordinate(withNormalizedOffset: .zero).withOffset(point)
    }

    private func swipePanelUp() {
        let handle = app.buttons["Settings panel"]
        XCTAssertTrue(handle.waitForExistence(timeout: 10))
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -200)))
        settle(1)
    }

    private func replaceText(_ field: XCUIElement, with text: String) {
        // A number field starts with its value selected: typing replaces it.
        field.tap()
        settle(1)
        field.typeText(text)
    }

    private func waitUntilEnabled(_ element: XCUIElement, _ timeout: TimeInterval) {
        expectation(
            for: NSPredicate(format: "exists == true AND isEnabled == true"),
            evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func shot(_ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["SHOTS_DIR"] else { return }
        // Drawn once more so the pixels are the way up the screen is.
        let image = XCUIScreen.main.screenshot().image
        let upright = UIGraphicsImageRenderer(size: image.size).image { _ in
            image.draw(at: .zero)
        }
        let file = URL(fileURLWithPath: directory)
            .appendingPathComponent("\(isPad ? "ipad" : "iphone")-\(name).png")
        do {
            try XCTUnwrap(upright.pngData()).write(to: file)
        } catch {
            XCTFail("screenshot \(name): \(error)")
        }
    }
}
