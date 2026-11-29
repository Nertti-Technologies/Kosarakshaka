import XCTest

/// Hitch measurements for the app's main motions (T-088). Run with
/// `make perf-test`: the optimised Profile build, on a physical Mac with other
/// apps quit. Not part of `make test`.
///
/// XCTest runs a measured block once more than `iterationCount` (the first
/// run is a warm-up it discards), so every block must be repeatable: the
/// cleanup journey relaunches a fresh sandbox inside the block. Preparation
/// happens before `startMeasuring()`, so only the motion is measured.
final class MotionPerformanceTests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-KosaSandbox", (NSTemporaryDirectory() as NSString).appendingPathComponent("kosa-perf-" + UUID().uuidString),
                               "-KosaSandboxReset", "-KosaAutoScan", "-KosaWindowSize", size]
    }
    override func tearDown() { app.terminate() }

    /// The window size for this test (compact for the compact journey).
    var size: String { name.contains("Compact") ? "760x620" : "1440x900" }

    func options(iterations: Int = 3) -> XCTMeasureOptions {
        let o = XCTMeasureOptions()
        o.invocationOptions = [.manuallyStart, .manuallyStop]
        o.iterationCount = iterations
        return o
    }

    /// Waits until the scan has finished ("Select all safe" can act). Polls:
    /// expectation waits do not work inside a measure block.
    func ready() {
        if app.state != .runningForeground { app.launch() }
        enabled(app.buttons["select-safe"], "select all safe")
    }

    func enabled(_ e: XCUIElement, _ what: String) {
        XCTAssertTrue(e.waitForExistence(timeout: 60), what)
        let deadline = Date().addingTimeInterval(60)
        while !e.isEnabled && Date() < deadline { usleep(100_000) }
        XCTAssertTrue(e.isEnabled, "\(what) enabled")
    }

    func tap(_ e: XCUIElement, _ what: String) { enabled(e, what); e.click() }

    func startCleanup() {
        tap(app.buttons["select-safe"], "select all safe")
        tap(app.buttons["review-button"], "review")
        XCTAssertTrue(app.descendants(matching: .any)["review-list"].waitForExistence(timeout: 10), "review sheet")
        app.buttons["review-confirm"].click()
    }

    func sectionSwitch(duringCleanup: Bool) {
        ready()
        if duringCleanup { startCleanup() }
        let nav = (app.buttons["nav-History"], app.buttons["nav-Watershed"])
        XCTAssertTrue(nav.0.exists && nav.1.exists)
        measure(metrics: [XCTHitchMetric(application: app)], options: options()) {
            startMeasuring()
            nav.0.click()
            nav.1.click()
            stopMeasuring()
        }
    }

    func test1_SectionSwitch_Idle() { sectionSwitch(duringCleanup: false) }

    func test1_SectionSwitch_DuringCleanup() { sectionSwitch(duringCleanup: true) }

    /// Relaunched for each run: a second expand in the same window did not
    /// open the list for the test runner (macOS 27), though it does by hand.
    func test2_CompactListExpandCollapse() {
        measure(metrics: [XCTHitchMetric(application: app)], options: options()) {
            app.terminate()
            app.launch()
            ready()
            startMeasuring()
            tap(app.buttons["expand-list"], "expand")
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'row-'")).firstMatch.waitForExistence(timeout: 30), "rows after expanding")
            tap(app.buttons["collapse-list"], "collapse")
            XCTAssertTrue(app.buttons["expand-list"].waitForExistence(timeout: 5), "expand button again")
            stopMeasuring()
        }
    }

    func test3_ListShowHide_Wide() {
        ready()
        measure(metrics: [XCTHitchMetric(application: app)], options: options()) {
            startMeasuring()
            app.buttons["Hide list"].firstMatch.click()
            app.buttons["Show list"].firstMatch.click()
            stopMeasuring()
        }
    }

    /// Confirm to the report: measured while the map animates (fronts, tide,
    /// wet sand). Each run relaunches on a fresh sandbox, so there is always
    /// something to clean.
    func test4_ConfirmToReport() {
        measure(metrics: [XCTHitchMetric(application: app)], options: options()) {
            app.terminate()
            app.launch()
            ready()
            tap(app.buttons["select-safe"], "select all safe")
            tap(app.buttons["review-button"], "review")
            XCTAssertTrue(app.descendants(matching: .any)["review-list"].waitForExistence(timeout: 10), "review sheet")
            startMeasuring()
            app.buttons["review-confirm"].click()
            XCTAssertTrue(app.descendants(matching: .any)["report-verified"].waitForExistence(timeout: 60), "report")
            stopMeasuring()
        }
    }
}
