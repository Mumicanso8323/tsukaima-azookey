import SwiftUI

/// 今日タブから開く画面
enum TodayRoute: Hashable {
    case notices
    case mails
    case orders
    case survey
    case notice(String)
    case mail(String)
    case lecture(Int)
}

/// 「今日」タブ(web 版 tabs.today のネイティブ版)。
/// 録音 → アンケート/聴き比べ → 注文の確認 → 起床アラーム → 授業 → 予定 → TRPG → 締切 → 未読の重要なもの
struct TodayScreen: View {
    @State private var path: [TodayRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            TodayHomeView()
                .navigationTitle("今日")
                .navigationDestination(for: TodayRoute.self) { route in
                    switch route {
                    case .notices: TodayNoticesView()
                    case .mails: TodayMailsView()
                    case .orders: TodayOrdersView()
                    case .survey: SurveyScreen()
                    case .notice(let id): TodayNoticeDetailView(id: id)
                    case .mail(let id): TodayMailDetailView(id: id)
                    case .lecture(let id): TodayLectureDetailView(id: id)
                    }
                }
        }
    }
}

struct TodayHomeView: View {
    /// 画面を作り直しても内容が消えないように、読み込みと内容は TodayStore が持つ
    @ObservedObject private var store = TodayStore.shared
    @EnvironmentObject private var rec: TsukaimaRecorderEngine
    @Environment(\.scenePhase) private var phase

    /// 声の聴き比べは web のページ(api.yusukedoi.com)で開く
    static let voiceAbURL = URL(string: "https://api.yusukedoi.com/voice-ab.html")!

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let data = store.data {
                    if let stale = store.stale {
                        staleRow(stale)
                    }
                    content(data)
                } else if let error = store.error {
                    TodayLoadError(message: error) { Task { await store.refresh(force: true) } }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 60)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .refreshable { await store.refresh(force: true) }
        // 最初の表示と、詳細から戻った時(既読などを反映)。重なりは TodayStore がまとめる
        .onAppear {
            if store.data != nil { TsukaimaPerf.shared.sinceLaunch(store.stale == nil ? "home" : "home(previous)") }
            Task { await refreshAndReport() }
        }
        .onChange(of: phase) { _, p in if p == .active { Task { await refreshAndReport() } } }
        .todayToast(Binding(get: { store.toast }, set: { store.toast = $0 }))
    }

    private func refreshAndReport() async {
        let wasEmpty = store.data == nil || store.stale != nil
        await store.refresh()
        if wasEmpty, store.data != nil, store.stale == nil { TsukaimaPerf.shared.sinceLaunch("home fresh") }
        TsukaimaPerf.shared.flush()
    }

    /// 前回の内容を出している間の 1 行。更新に失敗した時は押して読み直せる
    private func staleRow(_ stale: TodayStore.Stale) -> some View {
        // 端末の言語や 12 時間表示の設定に左右されない形(アプリのほかの時刻と同じ)
        let c = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: stale.at)
        let hm = String(format: "%d:%02d", c.hour ?? 0, c.minute ?? 0)
        let time = stale.sameDay ? hm : "\(c.month ?? 0)/\(c.day ?? 0) \(hm)"
        return HStack(spacing: 8) {
            if store.loading { ProgressView().controlSize(.small) }
            Text("\(time) の内容")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !store.loading {
                Button {
                    Task { await store.refresh(force: true) }
                } label: {
                    Text("再読み込み").font(.caption.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
        }
        .frame(minHeight: 44)
        .accessibilityIdentifier("today.stale")
    }

    @ViewBuilder
    private func content(_ d: TodayJSON) -> some View {
        if let claudeUsage = store.claudeUsage {
            TodayClaudeUsageCard(usage: claudeUsage)
        }

        // ひまな時アンケート(未回答があるときだけ。以前は使い魔チャットの最上部に固定していて
        // スクロールしないと見えなかったため、今日タブのここに移した)
        if store.surveyOpen > 0 {
            NavigationLink(value: TodayRoute.survey) {
                TodayLinkRow(icon: "📮", label: "ひまな時アンケート(\(store.surveyOpen)問)", sub: "暇なときにでも")
            }
            .buttonStyle(.plain)
        }

        recordButton(d)

        if d["voice_ab"]["pending"].truthy {
            Link(destination: Self.voiceAbURL) {
                TodayLinkRow(icon: "🔊", label: "声の聴き比べ(未回答)", sub: "候補音声を聴いて投票")
            }
            .buttonStyle(.plain)
        }

        ordersBlock(d)

        // 起床アラーム(授業がある日だけ)
        if d["alarm"]["has_class"].truthy {
            HStack(spacing: 10) {
                Text("⏰").font(.title3)
                Text(d["alarm"]["text"].s)
                Spacer(minLength: 0)
            }
            .todayCard()
        }

        if store.stale?.sameDay ?? true {
            TodayClassesSection(data: d, reload: { await store.refresh(force: true) }, toast: { store.toast = $0 })
                .disabled(store.stale != nil)
        }
        scheduleBlock(d)
        trpgBlock(d)
        deadlinesBlock(d)
        importantBlock()
    }

    // 録音(その場で開始・停止。以前は使い魔タブの録音画面へ遷移していたが、
    // 今日タブから動かずに録音できるよう rec を直接操作する。履歴・全機能は使い魔タブの「録音」に残す)
    @ViewBuilder
    private func recordButton(_ d: TodayJSON) -> some View {
        switch rec.phase {
        case .idle:
            // 前回の内容の授業名で録音を始めない
            let cur = store.stale == nil ? d["current"] : TodayJSON.null
            let title = cur.truthy ? "\(cur["title"].s) を録音" : "録音して文字起こし"
            Button {
                rec.start(course: cur.truthy ? cur["title"].s : nil)
            } label: {
                HStack(spacing: 10) {
                    Circle().fill(.white).frame(width: 12, height: 12)
                    Text(title).font(.headline).lineLimit(2)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(Color.red, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
        case .recording, .finishing:
            TodayRecordingCard(rec: rec).padding(.top, 8)
        }
    }

    // 注文: いちばん大事な 1 件だけカードで、残りは 1 行にまとめて「注文」画面へ
    @ViewBuilder
    private func ordersBlock(_ d: TodayJSON) -> some View {
        let all = d["orders"].arr + d["orders_recent"].arr
        let top = TodayOrderLogic.pickTop(all)
        if let top {
            TodayOrderCard(order: top, reload: { await store.refresh(force: true) }, toast: { store.toast = $0 })
                // 承認と支払いは新しい内容が届いてから(済んだ注文をもう一度承認しないように)
                .disabled(store.stale != nil)
                .opacity(store.stale != nil ? 0.6 : 1)
        }
        let others = all.filter { $0 != top }
        if !others.isEmpty {
            NavigationLink(value: TodayRoute.orders) {
                TodayLinkRow(icon: "🛒", label: "注文 \(others.count)件", sub: TodayOrderLogic.rowSub(others))
            }
            .buttonStyle(.plain)
        }
    }

    // 予定(休講・補講・教室変更 / iCloud の今日の予定)
    @ViewBuilder
    private func scheduleBlock(_ d: TodayJSON) -> some View {
        let changes: [TodayScheduleRow] = d["changes"].arr.map {
            TodayScheduleRow(time: TodayFmt.md($0["start"].s), title: $0["title"].s, sub: $0["note"].s, tag: "変更", role: "", prep: "")
        }
        let personal: [TodayScheduleRow] = d["personal"].arr.map { p in
            TodayScheduleRow(time: p["note"].s.hasPrefix("終日") ? "終日" : TodayFmt.hm(p["start"].s),
                             title: p["title"].s,
                             sub: p["location"].truthy ? "📍 " + p["location"].s : "",
                             tag: "", role: p["trpg_role"].s, prep: p["kp_prep"]["text"].s)
        }
        let rows = changes + personal
        if !rows.isEmpty {
            TodaySectionHeader(title: "予定")
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, x in
                    if i > 0 { Divider() }
                    x
                }
            }
            .todayCard()
        }
    }

    // TRPG(今日から先。KP は準備目安つき)
    @ViewBuilder
    private func trpgBlock(_ d: TodayJSON) -> some View {
        let list = d["trpg_upcoming"].arr
        if !list.isEmpty {
            TodaySectionHeader(title: "TRPG")
            VStack(spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.offset) { i, t in
                    if i > 0 { Divider() }
                    TodayScheduleRow(time: TodayFmt.md(t["start"].s), title: t["title"].s, sub: "", tag: "",
                                     role: t["trpg_role"].s, prep: t["kp_prep"]["text"].s)
                }
            }
            .todayCard()
        }
    }

    // 締切(2 週間以内。それより先は折りたたみ)
    @ViewBuilder
    private func deadlinesBlock(_ d: TodayJSON) -> some View {
        let all = d["deadlines"].arr
        if !all.isEmpty {
            let soon = all.filter { TodayFmt.daysTo($0["start"].s) <= 14 }
            let later = all.filter { TodayFmt.daysTo($0["start"].s) > 14 }
            TodaySectionHeader(title: "締切")
            VStack(alignment: .leading, spacing: 0) {
                if soon.isEmpty {
                    Text("2 週間以内の締切はありません").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 6)
                }
                ForEach(Array(soon.enumerated()), id: \.offset) { i, c in
                    if i > 0 { Divider() }
                    TodayDeadlineRow(c: c)
                }
                if !later.isEmpty {
                    DisclosureGroup {
                        ForEach(Array(later.enumerated()), id: \.offset) { i, c in
                            if i > 0 { Divider() }
                            TodayDeadlineRow(c: c)
                        }
                    } label: {
                        Text("その先 \(later.count) 件").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(.top, 6)
                }
            }
            .todayCard()
        }
    }

    // 未読の重要なもの + 一覧へ
    @ViewBuilder
    private func importantBlock() -> some View {
        TodaySectionHeader(title: "未読の重要なもの")
        if store.important.isEmpty {
            TodayEmpty(text: "重要な未読はありません")
        }
        ForEach(Array(store.important.enumerated()), id: \.offset) { _, x in
            let card = TodayItemCard(item: x.item, isMail: x.isMail)
            NavigationLink(value: card.route) { card }.buttonStyle(.plain)
        }
        HStack(spacing: 10) {
            NavigationLink(value: TodayRoute.notices) {
                TodayLinkRow(icon: "📢", label: "お知らせ", sub: "すべて見る")
            }
            .buttonStyle(.plain)
            NavigationLink(value: TodayRoute.mails) {
                TodayLinkRow(icon: "📩", label: "メール", sub: "すべて見る")
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }
}

/// 予定・TRPG の 1 行(時刻 | 題名 + 場所 + KP 準備目安)。TRPG は左に色の帯
struct TodayScheduleRow: View {
    let time: String
    let title: String
    let sub: String
    let tag: String
    let role: String
    let prep: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if !role.isEmpty {
                RoundedRectangle(cornerRadius: 2).fill(TodayColors.trpg(role)).frame(width: 3)
            }
            Text(time)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if !tag.isEmpty { TodayBadge(text: tag, color: .orange) }
                    Text(title).font(.body.weight(.semibold))
                    if !role.isEmpty { TodayTrpgChip(role: role) }
                }
                if !sub.isEmpty { Text(sub).font(.caption).foregroundStyle(.secondary) }
                if !prep.isEmpty { Text(prep).font(.caption).foregroundStyle(TodayColors.trpg(role)) }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
    }
}

/// 締切の 1 行(「今日」「明日」「あと N 日」+ 日付・時刻・リンク/メモ)
struct TodayDeadlineRow: View {
    let c: TodayJSON

    var body: some View {
        let start = c["start"].s
        let n = TodayFmt.daysTo(start)
        let note = c["note"].s
        let url = note.range(of: "^https?:", options: .regularExpression) != nil ? URL(string: note) : nil
        let time = start.count > 10 && TodayFmt.hm(start) != "00:00" ? " " + TodayFmt.hm(start) : ""
        HStack(alignment: .top, spacing: 10) {
            Text(TodayFmt.dueLabel(start))
                .font(.caption.weight(.bold))
                .foregroundStyle(n <= 1 ? Color.white : n <= 3 ? Color.orange : Color.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(n <= 1 ? TodayColors.hot : n <= 3 ? TodayColors.warm.opacity(0.16) : Color.gray.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: 6))
                .frame(minWidth: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(c["title"].s).font(.body.weight(.semibold))
                HStack(spacing: 0) {
                    Text(TodayFmt.md(start) + time)
                    if let url {
                        Text(" · ")
                        Link("開く", destination: url)
                    } else if !note.isEmpty {
                        Text(" · " + note)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
    }
}

/// 今日タブ内で録音中(または仕上げ中)を示すカード。その場で経過時間・停止だけ出す。
/// 一覧・波形・文字起こしの全機能は使い魔タブの「録音」に残る(rec は同じ TsukaimaRecorderEngine を共有)。
struct TodayRecordingCard: View {
    @ObservedObject var rec: TsukaimaRecorderEngine

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(.white).frame(width: 12, height: 12)
            if rec.phase == .recording {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text("録音中 \(Self.mmss(rec.startedAt, at: ctx.date))")
                        .font(.headline).monospacedDigit()
                }
            } else {
                Text("文字起こしを仕上げています…").font(.headline)
            }
            Spacer(minLength: 8)
            if rec.phase == .recording {
                Button("停止") { rec.stop() }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.25), in: Capsule())
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .background(Color.red, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    static func mmss(_ started: Date?, at now: Date) -> String {
        guard let started else { return "00:00" }
        let t = max(0, Int(now.timeIntervalSince(started)))
        return String(format: "%02d:%02d", t / 60, t % 60)
    }
}
