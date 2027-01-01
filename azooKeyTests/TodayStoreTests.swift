//
//  TodayStoreTests.swift
//  ホームの内容: 端末に残した前回の内容をすぐ出す・重なった読み込みを 1 回にまとめる・失敗しても前の内容を残す
//

import Foundation
import XCTest
@testable import azooKey

@MainActor
final class TodayStoreTests: XCTestCase {
    private var cache: URL!
    private var calls: [String] = []
    private var failing: Set<String> = []
    private var gate: CheckedContinuation<Void, Never>?
    private var holdPath: String?
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        cache = FileManager.default.temporaryDirectory.appendingPathComponent("today-\(UUID().uuidString).json")
        calls = []
        failing = []
        gate = nil
        holdPath = nil
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: cache)
    }

    private func body(_ path: String) -> String {
        switch path {
        case "/api/today": #"{"classes":[{"title":"A"}],"current":{"title":"A"},"deadlines":[{"title":"D"}]}"#
        case "/api/notices": #"[{"id":"n1","read":false},{"id":"n2","read":true}]"#
        case "/api/mails": #"[{"id":"m1","read":false}]"#
        case "/api/survey": #"{"open":[1,2]}"#
        default: "{}"
        }
    }

    private func makeStore() -> TodayStore {
        TodayStore(fetch: { [unowned self] path, _ in
            calls.append(path)
            if path == holdPath {
                holdPath = nil
                await withCheckedContinuation { gate = $0 }
            }
            if failing.contains(path) { throw TsukaimaAPIError.http(500, "x") }
            return Data(body(path).utf8)
        }, cacheURL: cache, now: { [unowned self] in clock })
    }

    private func todayCalls() -> Int { calls.filter { $0 == "/api/today" }.count }

    private func waitForGate() async {
        for _ in 0..<500 where gate == nil { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertNotNil(gate)
    }

    func testFreshLoadShowsEverything() async {
        let store = makeStore()
        await store.refresh()
        XCTAssertNil(store.stale)
        XCTAssertEqual(store.data?["classes"].arr.count, 1)
        XCTAssertEqual(store.important.count, 2)
        XCTAssertEqual(store.surveyOpen, 2)
    }

    func testPreviousContentIsShownBeforeAnyRequest() async {
        await makeStore().refresh()
        calls = []
        let store = makeStore()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(store.data?["classes"].arr.count, 1)
        XCTAssertEqual(store.stale?.sameDay, true)
        XCTAssertEqual(store.important.count, 2)
    }

    func testContentFromAnotherDayDropsThatDaysBlocks() async {
        await makeStore().refresh()
        clock = clock.addingTimeInterval(3 * 86400)
        let store = makeStore()
        XCTAssertEqual(store.stale?.sameDay, false)
        XCTAssertEqual(store.data?["classes"].arr.count, 0)
        XCTAssertEqual(store.data?["current"].truthy, false)
        XCTAssertEqual(store.data?["deadlines"].arr.count, 1)
    }

    func testOverlappingRefreshesFetchOnce() async {
        let store = makeStore()
        holdPath = "/api/today"
        let first = Task { await store.refresh() }
        await waitForGate()
        let second = Task { await store.refresh() }
        await Task.yield()
        gate?.resume()
        await first.value
        await second.value
        XCTAssertEqual(todayCalls(), 1)
    }

    func testForcedRefreshWhileLoadingFetchesAgain() async {
        let store = makeStore()
        holdPath = "/api/today"
        let first = Task { await store.refresh() }
        await waitForGate()
        let second = Task { await store.refresh(force: true) }
        for _ in 0..<20 { await Task.yield() }
        gate?.resume()
        await first.value
        await second.value
        XCTAssertEqual(todayCalls(), 2)
    }

    func testRefreshRightAfterAnotherIsMerged() async {
        let store = makeStore()
        await store.refresh()
        await store.refresh()
        XCTAssertEqual(todayCalls(), 1)
        clock = clock.addingTimeInterval(5)
        await store.refresh()
        XCTAssertEqual(todayCalls(), 2)
    }

    func testFailureKeepsPreviousContent() async {
        await makeStore().refresh()
        failing = ["/api/today", "/api/notices"]
        let store = makeStore()
        await store.refresh()
        XCTAssertNotNil(store.data)
        XCTAssertNotNil(store.stale)
        XCTAssertNil(store.error)
        XCTAssertNotNil(store.toast)
        XCTAssertEqual(store.important.count, 2)
    }

    func testOneSlowRequestDoesNotHoldTheOtherBlocks() async {
        let store = makeStore()
        holdPath = "/api/notices"
        let first = Task { await store.refresh() }
        await waitForGate()
        for _ in 0..<500 where store.data == nil || store.important.isEmpty || store.surveyOpen == 0 {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNotNil(store.data)
        XCTAssertNil(store.stale)
        XCTAssertEqual(store.important.count, 1)
        XCTAssertEqual(store.surveyOpen, 2)
        gate?.resume()
        await first.value
        XCTAssertEqual(store.important.count, 2)
    }

    func testFailedReloadLocksTheContentAgain() async {
        let store = makeStore()
        await store.refresh()
        failing = ["/api/today"]
        await store.refresh(force: true)
        XCTAssertNotNil(store.data)
        XCTAssertNotNil(store.stale)
    }

    func testFailureWithNothingSavedShowsError() async {
        failing = ["/api/today"]
        let store = makeStore()
        await store.refresh()
        XCTAssertNil(store.data)
        XCTAssertNotNil(store.error)
    }
}
