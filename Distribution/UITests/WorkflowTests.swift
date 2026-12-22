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
        combo.tap()
        let search = app.textFields["presets.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("Sidewinder X1")
        let printer = app.buttons["Artillery Sidewinder X1 0.4 nozzle"].firstMatch
        XCTAssertTrue(printer.waitForExistence(timeout: 10))
        printer.tap()
        let chosen = NSPredicate(format: "label CONTAINS 'Sidewinder X1'")
        expectation(for: chosen, evaluatedWith: combo)
        waitForExpectations(timeout: 60)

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

    // MARK: Steps

    private var combo: XCUIElement { app.buttons["combo.machine"] }

    private func launch(tab: String) {
        app = XCUIApplication()
        app.launchArguments = ["-tips.enabled", "NO", "-orcapad.initialTab", tab]
        app.launch()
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
