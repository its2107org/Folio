import XCTest

/// Real finger gestures on the reading screen: swipes, partial drags and taps must move exactly one page.
final class FolioSwipeTests: XCTestCase {
    var app: XCUIApplication!
    var shots: URL?

    override func setUpWithError() throws {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = ["-FolioUITest"]
        app.launch()
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"] {
            shots = URL(fileURLWithPath: dir)
            try? FileManager.default.createDirectory(at: shots!, withIntermediateDirectories: true)
        }
    }

    private var pageLabel: XCUIElement { app.staticTexts["folio.page"] }

    /// "12 of 340" -> (12, 340)
    private func page() -> (Int, Int)? {
        guard pageLabel.exists else { return nil }
        let parts = pageLabel.label.components(separatedBy: " of ")
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]) else { return nil }
        return (a, b)
    }

    private var debug: String {
        let d = app.staticTexts["folio.debug"]
        return d.exists ? d.label : "no readout"
    }

    /// True when the app's own record of the last drag shows it was too slow and short to turn a page.
    private func lastDragWasWeak() -> Bool {
        let parts = debug.components(separatedBy: " | ").filter { $0.hasPrefix("start ") }
        guard let last = parts.last else { return false }
        let f = last.split(separator: " ")
        func value(_ key: String) -> Double? {
            guard let i = f.firstIndex(of: Substring(key)), i + 1 < f.count else { return nil }
            return Double(f[i + 1])
        }
        guard let start = value("start"), let off = value("off"), let v = value("v"), let target = value("target") else { return false }
        let width = app.windows.firstMatch.frame.width
        let moved = abs(off - start * width)
        return abs(v) < 0.2 && moved < width / 3 && abs(target - start * width) < 1
    }

    private func settle(from before: Int? = nil) {
        // Let the page finish sliding (the number updates when it lands), then wait until it stops changing.
        Thread.sleep(forTimeInterval: 0.7)
        // On a slow test machine the slide can take longer: give an expected change up to 3 more seconds.
        if let before {
            for _ in 0..<10 where page()?.0 == before { Thread.sleep(forTimeInterval: 0.3) }
        }
        var last = page()?.0
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.35)
            let now = page()?.0
            if now == last { return }
            last = now
        }
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent("\(name).png"))
    }

    /// A deliberate drag: moves at the given speed, then holds still before letting go.
    private func drag(from: CGFloat, to: CGFloat, speed: CGFloat, hold: TimeInterval) {
        let a = app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: 0.5))
        let b = app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5))
        a.press(forDuration: 0.1, thenDragTo: b, withVelocity: XCUIGestureVelocity(speed), thenHoldForDuration: hold)
    }

    func testPagesTurnOneAtATime() throws {
        XCTAssertTrue(pageLabel.waitForExistence(timeout: 30), "Reading screen didn't open")
        // Wait for exact page counts.
        var total = 0
        for _ in 0..<90 {
            let t = page()?.1 ?? 0
            Thread.sleep(forTimeInterval: 1)
            if t == (page()?.1 ?? -1), t > 0, t == total { break }
            total = t
        }
        settle()
        shot("swipe-0-start")
        guard var (p, _) = page() else { return XCTFail("No page number") }
        let step = app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height && app.windows.firstMatch.frame.width >= 900 ? 2 : 1

        // Quick swipes forward.
        for i in 1...6 {
            app.swipeLeft()
            settle(from: p)
            var now = page()?.0 ?? -1
            if i == 1, now == p, !debug.contains("touch on") {
                // The simulator sometimes drops the very first synthetic touch before it reaches the app
                // (the app logs every touch in its window and saw none). Note it and try again.
                XCTContext.runActivity(named: "First swipe never reached the app; retrying") { _ in }
                print("NOTE: first swipe never reached the app; retrying")
                app.swipeLeft()
                settle()
                now = page()?.0 ?? -1
            }
            XCTAssertEqual(now, p + step, "Swipe \(i) forward went from page \(p) to \(now); \(debug)")
            p = now
            if i == 3 { shot("swipe-1-after-3") }
        }
        // Quick swipes back.
        for i in 1...3 {
            app.swipeRight()
            settle(from: p)
            let now = page()?.0 ?? -1
            XCTAssertEqual(now, p - step, "Swipe \(i) back went from page \(p) to \(now); \(debug)")
            p = now
        }
        // Slow drag most of the way: turns the page.
        drag(from: 0.85, to: 0.2, speed: 700, hold: 0.3)
        settle()
        XCTAssertEqual(page()?.0, p + step, "A slow long drag should turn one page")
        p = page()?.0 ?? p
        // Small drag: page should spring back.
        drag(from: 0.6, to: 0.5, speed: 120, hold: 0.6)
        settle()
        XCTAssertEqual(page()?.0, p, "A small drag shouldn't turn the page")
        // Taps on the right and left edges.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        settle()
        XCTAssertEqual(page()?.0, p + step, "Tap on the right should turn forward")
        p = page()?.0 ?? p
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        settle()
        XCTAssertEqual(page()?.0, p - step, "Tap on the left should turn back")
        p = page()?.0 ?? p
        shot("swipe-2-after-taps")

        // Swipe right through to the end of this chapter and into the next: still one page each.
        let chapter = app.staticTexts["folio.chapter"].label
        var crossed = false
        for _ in 0..<400 {
            app.swipeLeft()
            settle(from: p)
            var now = page()?.0 ?? -1
            if now == p, lastDragWasWeak() {
                // The simulator delivered a feeble drag (almost no speed or distance), and the page rightly
                // sprang back. That's the test machine, not Folio; swipe again.
                print("NOTE: weak synthetic swipe (\(debug)); retrying")
                app.swipeLeft()
                settle(from: p)
                now = page()?.0 ?? -1
            }
            if now != p + step {
                XCTFail("Swipe went from page \(p) to \(now) (chapter \(app.staticTexts["folio.chapter"].label)); \(debug)")
                shot("swipe-fail")
                break
            }
            p = now
            if app.staticTexts["folio.chapter"].label != chapter {
                crossed = true
                shot("swipe-3-next-chapter")
                break
            }
        }
        XCTAssertTrue(crossed, "Never reached the next chapter")
        XCTAssertTrue(pageLabel.exists, "The book closed while swiping")
        // And back across the chapter boundary.
        app.swipeRight()
        settle()
        XCTAssertEqual(page()?.0, p - step, "Swiping back into the previous chapter should go back one page")
        // A few more back and forth across the boundary.
        app.swipeLeft(); settle()
        XCTAssertEqual(page()?.0, p, "Forward again across the chapter boundary")
        app.swipeRight(); settle()
        app.swipeRight(); settle()
        XCTAssertEqual(page()?.0, p - 2 * step, "Two back across the boundary")
        XCTAssertTrue(pageLabel.exists, "The book closed while swiping back")
        shot("swipe-4-back-across")
    }

    /// The "Page turn" style: each swipe or tap turns exactly one page with the book-like animation.
    func testPageTurnStyleTurnsOnePage() throws {
        app.terminate()
        app.launchArguments = ["-FolioUITest", "-FolioCurl"]
        app.launch()
        XCTAssertTrue(pageLabel.waitForExistence(timeout: 30), "Reading screen didn't open")
        var total = 0
        for _ in 0..<90 {
            let t = page()?.1 ?? 0
            Thread.sleep(forTimeInterval: 1)
            if t == (page()?.1 ?? -1), t > 0, t == total { break }
            total = t
        }
        settle()
        guard var (p, _) = page() else { return XCTFail("No page number") }
        let step = app.windows.firstMatch.frame.width > app.windows.firstMatch.frame.height && app.windows.firstMatch.frame.width >= 900 ? 2 : 1
        for i in 1...4 {
            app.swipeLeft()
            settle()
            var now = page()?.0 ?? -1
            if i == 1, now == p, !debug.contains("swipe") {
                app.swipeLeft(); settle(); now = page()?.0 ?? -1
            }
            XCTAssertEqual(now, p + step, "Page-turn swipe \(i) forward went from \(p) to \(now); \(debug)")
            p = now
            if i == 2 {
                // Catch the page mid-turn for the screenshots.
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
                Thread.sleep(forTimeInterval: 0.2)
                shot("turn-1-midway")
                settle()
                p = page()?.0 ?? p
            }
        }
        app.swipeRight()
        settle()
        XCTAssertEqual(page()?.0, p - step, "Page-turn swipe back should go back one page; \(debug)")
        p = page()?.0 ?? p
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        settle()
        XCTAssertEqual(page()?.0, p - step, "Tap on the left should go back one page")
        shot("turn-2-done")
    }
}
