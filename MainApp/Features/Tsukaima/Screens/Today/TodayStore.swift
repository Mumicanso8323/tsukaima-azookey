import Foundation

/// ホーム(今日)の内容。画面を作り直しても消さず、前回の応答を端末に残して開いた直後に出す。
/// 重なった読み込みは 1 回にまとめる。
@MainActor
final class TodayStore: ObservableObject {
    typealias Fetch = @MainActor (_ path: String, _ query: [String: String]) async throws -> Data

    static let shared = ProcessInfo.processInfo.arguments.contains("--today-mock")
        ? TodayStore.mock()
        : TodayStore(fetch: { try await TsukaimaAPI.shared.getData($0, query: $1) },
                     cacheURL: TodayStore.defaultCacheURL)

    /// UI テスト専用: 前回の内容(確認待ちの注文つき)だけがあり、読み直しが終わらない状態
    private static func mock() -> TodayStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("today-mock.json")
        let today = #"{"orders":[{"id":1,"status":"pending","site":"見本の店","summary":"見本の注文","items":["見本の品 ×1"],"total":"合計 ¥1,000"}],"deadlines":[]}"#
        try? JSONEncoder().encode(Cache(at: Date(), raw: ["today": Data(today.utf8)])).write(to: url)
        return TodayStore(fetch: { _, _ in
            try await Task.sleep(nanoseconds: 600_000_000_000)
            return Data()
        }, cacheURL: url)
    }

    struct Item: Hashable {
        let item: TodayJSON
        let isMail: Bool
    }

    /// 表示している内容が前回の取得のもの
    struct Stale: Equatable {
        let at: Date
        /// 前回の取得が今日(端末の日付)か。違う日の内容では、その日だけの欄を出さない
        let sameDay: Bool
    }

    @Published private(set) var data: TodayJSON?
    @Published private(set) var important: [Item] = []
    @Published private(set) var surveyOpen = 0
    @Published private(set) var claudeUsage: TodayClaudeUsage?
    @Published private(set) var stale: Stale?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published var toast: String?

    /// 直前の読み込みからこの間は、画面の出し直しや前面への復帰で読み直さない
    static let mergeWindow: TimeInterval = 1
    /// これより古い内容は、読み直しが終わるまで前回の内容として扱う
    static let freshFor: TimeInterval = 600

    private static let keys = ["today": "/api/today", "notices": "/api/notices",
                               "mails": "/api/mails", "survey": "/api/survey", "usage": "/api/claude-usage"]
    private static let listQuery = ["min_importance": "2", "limit": "8"]

    private let fetch: Fetch
    private let cacheURL: URL
    private let now: () -> Date
    private var raw: [String: Data] = [:]
    private var fetchedAt: Date?
    private var notices: TodayJSON?
    private var mails: TodayJSON?
    private var inflight: Task<Void, Never>?
    private var again = false
    private var lastFinished: Date?

    init(fetch: @escaping Fetch, cacheURL: URL, now: @escaping () -> Date = Date.init) {
        self.fetch = fetch
        self.cacheURL = cacheURL
        self.now = now
        restore()
    }

    static var defaultCacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("today-cache.json")
    }

    // MARK: - 端末に残した前回の内容

    private struct Cache: Codable {
        let at: Date
        let raw: [String: Data]
    }

    private func restore() {
        guard let file = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(Cache.self, from: file),
              let today = cache.raw["today"].flatMap(Self.json) else { return }
        raw = cache.raw
        fetchedAt = cache.at
        let sameDay = Calendar.current.isDate(cache.at, inSameDayAs: now())
        stale = Stale(at: cache.at, sameDay: sameDay)
        data = sameDay ? today : Self.withoutDayOnly(today)
        notices = cache.raw["notices"].flatMap(Self.json)
        mails = cache.raw["mails"].flatMap(Self.json)
        important = Self.unread(notices: notices, mails: mails)
        surveyOpen = cache.raw["survey"].flatMap(Self.json)?["open"].arr.count ?? 0
        claudeUsage = cache.raw["usage"].flatMap { try? JSONDecoder().decode(TodayClaudeUsage.self, from: $0) }
    }

    private func save() {
        guard let fetchedAt, let file = try? JSONEncoder().encode(Cache(at: fetchedAt, raw: raw)) else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? file.write(to: cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func json(_ data: Data) -> TodayJSON? {
        try? JSONDecoder().decode(TodayJSON.self, from: data)
    }

    /// 違う日の内容から、その日だけの欄(授業・予定・起床アラーム・声の聴き比べ)を除く
    static func withoutDayOnly(_ today: TodayJSON) -> TodayJSON {
        guard case .object(var o) = today else { return today }
        for key in ["classes", "current", "changes", "personal", "alarm", "voice_ab"] { o[key] = nil }
        return .object(o)
    }

    private static func unread(notices: TodayJSON?, mails: TodayJSON?) -> [Item] {
        let n = (notices?.arr ?? []).map { Item(item: $0, isMail: false) }
        let m = (mails?.arr ?? []).map { Item(item: $0, isMail: true) }
        return (n + m).filter { !$0.item["read"].truthy }
    }

    // MARK: - 読み込み

    /// `force` は操作(着席・注文など)の後と引っ張って更新。読み込み中なら、終わった後にもう 1 回読む。
    func refresh(force: Bool = false) async {
        if let inflight {
            if force { again = true }
            await inflight.value
            return
        }
        if !force, let lastFinished, now().timeIntervalSince(lastFinished) < Self.mergeWindow { return }
        if stale == nil, let fetchedAt, now().timeIntervalSince(fetchedAt) > Self.freshFor {
            let sameDay = Calendar.current.isDate(fetchedAt, inSameDayAs: now())
            stale = Stale(at: fetchedAt, sameDay: sameDay)
            if !sameDay, let d = data { data = Self.withoutDayOnly(d) }
        }
        loading = true
        let task = Task { @MainActor in
            repeat {
                again = false
                await load()
            } while again
            inflight = nil
            loading = false
            lastFinished = now()
        }
        inflight = task
        await task.value
    }

    private func get(_ key: String, query: [String: String] = [:]) async -> Result<Data, any Error> {
        do {
            return .success(try await fetch(Self.keys[key]!, query))
        } catch {
            return .failure(error)
        }
    }

    /// 欄ごとに届いた順に替える。どれか 1 つが遅くても、ほかの欄は待たせない。
    private func load() async {
        async let today = loadToday()
        async let noticesResult = loadList("notices")
        async let mailsResult = loadList("mails")
        async let usage: Void = loadUsage()
        async let survey: Void = loadSurvey()
        let failures = [await today, await noticesResult, await mailsResult]
        await usage
        await survey

        if let failure = failures.compactMap({ $0 }).first, !TodayAPI.isCancelled(failure) {
            if data == nil {
                error = TodayAPI.message(failure)
            } else {
                toast = "更新できませんでした(\(TodayAPI.message(failure)))"
            }
        }
        save()
    }

    private func loadToday() async -> (any Error)? {
        let failure: any Error
        switch await get("today") {
        case .success(let body):
            if let today = Self.json(body) {
                data = today
                raw["today"] = body
                fetchedAt = now()
                stale = nil
                error = nil
                TsukaimaPerf.shared.mark("home.today")
                save()
                return nil
            }
            failure = TsukaimaAPIError.decoding(CocoaError(.coderReadCorrupt))
        case .failure(let e):
            failure = e
        }
        // 読み直せなかった内容は前回の内容として扱う(注文などのボタンは新しい内容が届くまで押せない)
        if stale == nil, let fetchedAt, !TodayAPI.isCancelled(failure) {
            stale = Stale(at: fetchedAt, sameDay: Calendar.current.isDate(fetchedAt, inSameDayAs: now()))
        }
        return failure
    }

    private func loadList(_ key: String) async -> (any Error)? {
        switch await get(key, query: Self.listQuery) {
        case .success(let body):
            guard let list = Self.json(body) else { return TsukaimaAPIError.decoding(CocoaError(.coderReadCorrupt)) }
            raw[key] = body
            if key == "notices" { notices = list } else { mails = list }
            important = Self.unread(notices: notices, mails: mails)
            return nil
        case .failure(let e):
            return e
        }
    }

    // 使用量とアンケートは取れなくても知らせない(欄が前のまま、または出ないだけ)
    private func loadUsage() async {
        if case .success(let body) = await get("usage"),
           let value = try? JSONDecoder().decode(TodayClaudeUsage.self, from: body) {
            claudeUsage = value
            raw["usage"] = body
        }
    }

    private func loadSurvey() async {
        if case .success(let body) = await get("survey"), let value = Self.json(body) {
            surveyOpen = value["open"].arr.count
            raw["survey"] = body
        }
    }
}
