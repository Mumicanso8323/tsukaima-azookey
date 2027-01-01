import Foundation

/// 重さを実機で調べるための短い記録。画面の処理(主スレッド)が止まった時間と、起動や読み込みにかかった時間を
/// 端末に溜めて、hub の端末の記録(/api/device/log の app=perf)へ送る。本文や入力した文字は含めない。
/// どのスレッドから呼んでもよい(内部は lock で守る)。
final class TsukaimaPerf: @unchecked Sendable {
    static let shared = TsukaimaPerf()

    /// これより長く主スレッドが返らなければ記録する
    static let stallThreshold: TimeInterval = 0.25
    /// 返らないままこの長さになったら、返る前に記録を残す(本人が強制終了しても残る)
    static let stuckThreshold: TimeInterval = 2
    /// これより長くかかった処理を記録する
    static let slowStep: TimeInterval = 0.05

    private static let storeKey = "perf.lines"
    private static let keep = 300

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "tsukaima-perf", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var active = false
    private var pingAt: UInt64?
    private var pingID = 0
    private var stuckReported = false
    private var lastMark = "launch"
    private var reported: Set<String> = []

    private let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    /// アプリのプロセスが始まった時刻(取れない時は最初に触った時刻)
    static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }()

    // MARK: - 記録

    func add(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        var lines = UserDefaults.standard.stringArray(forKey: Self.storeKey) ?? []
        lines.append(clock.string(from: Date()) + " " + text)
        UserDefaults.standard.set(Array(lines.suffix(Self.keep)), forKey: Self.storeKey)
    }

    /// 今どこを実行しているかの目印。主スレッドが止まった時の記録に付ける。
    func mark(_ name: String) {
        lock.lock(); lastMark = name; lock.unlock()
    }

    /// 起動からの経過を記録する(名前ごとに 1 回だけ)
    func sinceLaunch(_ name: String) {
        mark(name)
        lock.lock()
        let first = reported.insert(name).inserted
        lock.unlock()
        guard first else { return }
        add(String(format: "launch+%.2fs %@", Date().timeIntervalSince(Self.processStart), name))
    }

    /// 同期の処理の時間を測る(長い時だけ残す)
    @discardableResult
    func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        mark(name)
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let sec = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            if sec >= Self.slowStep { add(String(format: "step %@ %.2fs", name, sec)) }
        }
        return try body()
    }

    /// タブや区分を切り替えた直後に呼ぶ。次に主スレッドが空くまでの時間を測る。
    func transition(_ name: String) {
        mark(name)
        let start = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [self] in
            let sec = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            if sec >= Self.slowStep { add(String(format: "switch %@ %.2fs", name, sec)) }
        }
    }

    // MARK: - 主スレッドの見張り(前面にいる間だけ)

    func setActive(_ on: Bool) {
        queue.async { [self] in
            active = on
            pingAt = nil  // 裏にいた時間を停止に数えない
            stuckReported = false
            if on, timer == nil {
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
                t.setEventHandler { [weak self] in self?.tick() }
                t.resume()
                timer = t
            } else if !on {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private func currentMark() -> String {
        lock.lock(); defer { lock.unlock() }
        return lastMark
    }

    private func tick() {
        guard active else { return }
        if let sent = pingAt {
            let waited = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e9
            if waited >= Self.stuckThreshold, !stuckReported {
                stuckReported = true
                add(String(format: "stuck over %.0fs after=%@", Self.stuckThreshold, currentMark()))
            }
            return
        }
        pingID += 1
        let id = pingID
        let sent = DispatchTime.now().uptimeNanoseconds
        let before = currentMark()
        pingAt = sent
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let sec = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e9
            self.queue.async {
                guard self.pingID == id, self.pingAt != nil else { return }
                self.pingAt = nil
                self.stuckReported = false
                if sec >= Self.stallThreshold {
                    self.add(String(format: "stall %.2fs before=%@ after=%@", sec, before, self.currentMark()))
                }
            }
        }
    }

    // MARK: - 送信

    @MainActor private var sending = false

    /// 溜まった行を hub へ送る。送れた分だけ消す。
    @MainActor
    func flush() {
        let lines = UserDefaults.standard.stringArray(forKey: Self.storeKey) ?? []
        guard !lines.isEmpty, !sending, TsukaimaAPI.shared.isPaired else { return }
        sending = true
        let build = Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "?"
        Task { @MainActor in
            defer { sending = false }
            guard (try? await TsukaimaAPI.shared.sendJSON("POST", "/api/device/log",
                                                          json: ["app": "perf", "lines": ["build \(build)"] + lines])) != nil else { return }
            self.drop(lines)
        }
    }

    private func drop(_ sent: [String]) {
        lock.lock(); defer { lock.unlock() }
        var rest = UserDefaults.standard.stringArray(forKey: Self.storeKey) ?? []
        for line in sent {
            if let i = rest.firstIndex(of: line) { rest.remove(at: i) }
        }
        UserDefaults.standard.set(rest, forKey: Self.storeKey)
    }
}
