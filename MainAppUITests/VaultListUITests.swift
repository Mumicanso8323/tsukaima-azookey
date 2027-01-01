import XCTest

/// 金庫の一覧(9 件以上の時に開く画面)を偽の 28 件で確かめる: 一覧と索引が出る・検索で見つかる・
/// 書き出しの前に確認が出る。`--vault-mock --vault-many` は偽の値で、Face ID は出ない。
final class VaultListUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--vault-mock", "--vault-many"]
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func openList() {
        let load = element("vault.load")
        XCTAssertTrue(load.waitForExistence(timeout: 30))
        load.tap()
        let open = element("vault.open")
        XCTAssertTrue(open.waitForExistence(timeout: 10), "一覧を開く行が出ない")
        open.tap()
        XCTAssertTrue(element("vault.row.alpha-mock").waitForExistence(timeout: 10), "一覧が出ない")
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testListAndIndex() {
        openList()
        XCTAssertTrue(element("vault.row.123mart-mock").exists)
        let last = element("vault.row.見本銀行-mock")
        XCTAssertFalse(last.exists && last.isHittable, "最後の項目が最初から見えていて索引の確認にならない")
        let index = element("vault.index")
        XCTAssertTrue(index.waitForExistence(timeout: 5), "索引が出ない")
        keep("vault-list")
        // 見出しは 28 個・1 個 20pt で、索引の中央に並ぶ。いちばん下の「他」を押す
        let height = index.frame.height
        let y = height / 2 + min(height, 28 * 20) / 2 - 8
        index.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y / height)).tap()
        XCTAssertTrue(last.waitForExistence(timeout: 5) && last.isHittable, "索引を押しても最後の見出しへ移らない")
        keep("vault-list-after-index")
    }

    func testSearchFindsSite() {
        openList()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "検索欄が無い")
        field.tap()
        field.typeText("CHARL")
        XCTAssertTrue(element("vault.row.charlie-mock").waitForExistence(timeout: 10), "大文字で打つと見つからない")
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: element("vault.row.alpha-mock"))], timeout: 10),
                       .completed, "当たらない項目が残る")
        keep("vault-search")
    }

    func testExportAsksBeforeWriting() {
        openList()
        let export = element("vault.export")
        XCTAssertTrue(export.waitForExistence(timeout: 10))
        export.tap()
        let confirm = app.buttons["CSV で書き出す(Face ID)"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "書き出しの前の確認が出ない")
        XCTAssertTrue(app.staticTexts["金庫の28件を書き出しますか"].exists)
        keep("vault-export-confirm")
        confirm.tap()
        // 保存先を選ぶ画面(システムの画面)。文言は端末の言語による
        let picker = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "キャンセル", "Save", "保存", "Move", "移動"])).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 20), "保存先を選ぶ画面が出ない")
        Thread.sleep(forTimeInterval: 2)
        keep("vault-export-picker")
    }

    /// アプリのフォルダに書き出した CSV が残っている時: 金庫の画面と一覧に知らせが出て、確認を押した時だけ消える
    func testLeftoverExportIsReportedAndDeletedOnlyAfterConfirm() {
        app.terminate()
        app.launchArguments = ["--vault-mock", "--vault-many", "--vault-leftover"]
        app.launch()
        let warning = element("vault.leftover")
        XCTAssertTrue(warning.waitForExistence(timeout: 30), "金庫の画面に知らせが出ない")
        openList()
        XCTAssertTrue(warning.waitForExistence(timeout: 10), "一覧に知らせが出ない")
        keep("vault-leftover")
        element("vault.leftover.delete").tap()
        let confirm = app.buttons["CSV を削除する"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "確認なしで消える")
        XCTAssertTrue(warning.exists)
        keep("vault-leftover-confirm")
        confirm.tap()
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: warning)], timeout: 10),
                       .completed, "削除しても知らせが残る")
    }

}
