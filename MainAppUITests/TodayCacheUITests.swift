import XCTest

/// ホームを開いた直後: 前回の内容が時刻つきで出て、新しい内容が届くまで注文を承認できないことを確かめる。
/// `--today-mock` は前回の内容だけがあり、読み直しが終わらない状態。
final class TodayCacheUITests: XCTestCase {
    func testPreviousContentIsShownAndOrderIsLocked() {
        let app = XCUIApplication()
        app.launchArguments = ["--claude-mock", "--today-mock"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["ホーム"].waitForExistence(timeout: 30))
        app.tabBars.buttons["ホーム"].tap()
        if app.segmentedControls["home.segments"].waitForExistence(timeout: 10) {
            app.segmentedControls["home.segments"].buttons["今日"].tap()
        }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "の内容")).firstMatch.waitForExistence(timeout: 20),
                      "前回の内容の時刻が出ない")
        let approve = app.buttons["注文する"]
        XCTAssertTrue(approve.waitForExistence(timeout: 20), "前回の注文が出ない")
        XCTAssertFalse(approve.isEnabled, "読み直しの前に注文できてしまう")
        XCTAssertFalse(app.buttons["やめる"].isEnabled, "読み直しの前に取り消しができてしまう")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "today-previous-content"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
