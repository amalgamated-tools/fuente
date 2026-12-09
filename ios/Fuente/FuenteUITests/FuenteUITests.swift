//
//  FuenteUITests.swift
//  FuenteUITests
//
//  Created by Patrick Veverka on 6/20/26.
//

import XCTest

final class FuenteUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    // Opening a fuente://setup link (what the Camera app does after
    // scanning `fuente setup-qr`) asks before changing anything.
    @MainActor
    func testSetupLinkShowsConfirmation() throws {
        let app = XCUIApplication()
        app.launch()

        app.open(URL(string: "fuente://setup?server=http%3A%2F%2F192.168.1.10%3A8080&token=0123456789abcdef0123456789abcdef")!)

        // iOS may ask "Open in Fuente?" first.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let open = springboard.buttons["Open"]
        if open.waitForExistence(timeout: 3) { open.tap() }

        XCTAssertTrue(app.navigationBars["Server Setup"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["http://192.168.1.10:8080"].exists)
        XCTAssertTrue(app.buttons["Connect"].exists)

        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Server Setup"].waitForNonExistence(timeout: 5))
    }

    // A link opened while Settings is showing closes Settings, then shows
    // the confirmation once Settings has gone.
    @MainActor
    func testSetupLinkWhileSettingsOpen() throws {
        let app = XCUIApplication()
        app.launch()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))

        app.open(URL(string: "fuente://setup?server=http%3A%2F%2F192.168.1.10%3A8080&token=0123456789abcdef0123456789abcdef")!)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let open = springboard.buttons["Open"]
        if open.waitForExistence(timeout: 3) { open.tap() }

        XCTAssertTrue(app.navigationBars["Server Setup"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Settings"].exists)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Server Setup"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
