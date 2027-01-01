import SwiftUI
import UIKit

/// 金庫の一覧の並びと見出し(画面から切り離して試験できる形)。
enum VaultIndex {
    struct Group: Identifiable, Equatable {
        let id: String
        let sites: [SettingsVaultSite]
    }

    /// 大文字と小文字を分けない(a A b B)。同じつづりなら小文字が先。
    static func precedes(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        if x != y { return x < y }
        return a > b  // ASCII では小文字の方が大きい
    }

    /// 見出し: A〜Z、数字と記号は「#」、かな・漢字は「他」
    static func key(_ site: String) -> String {
        guard let c = site.first else { return "#" }
        if c.isASCII { return c.isLetter ? c.uppercased() : "#" }
        return c.isLetter ? "他" : "#"
    }

    static func groups(_ sites: [SettingsVaultSite], query: String = "") -> [Group] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let hit = q.isEmpty ? sites : sites.filter { $0.site.localizedCaseInsensitiveContains(q) }
        let byKey = Dictionary(grouping: hit) { key($0.site) }
        return byKey.keys.sorted { rank($0) < rank($1) }.map { k in
            Group(id: k, sites: (byKey[k] ?? []).sorted { precedes($0.site, $1.site) })
        }
    }

    /// 「#」→ A〜Z →「他」
    private static func rank(_ k: String) -> String {
        switch k {
        case "#": return "0"
        case "他": return "2"
        default: return "1" + k
        }
    }

    /// 右端の索引で、触れた高さに当たる見出しの番号
    static func slot(y: CGFloat, height: CGFloat, count: Int) -> Int? {
        guard count > 0, height > 0 else { return nil }
        return min(max(Int(y / height * CGFloat(count)), 0), count - 1)
    }
}

/// 金庫の一覧。右端の索引・検索・書き出し。値の画面(sheet)は List の外側に 1 つだけ付ける。
struct SettingsVaultListView: View {
    let sites: [SettingsVaultSite]
    /// 削除して最新の一覧を親に反映する。失敗したら理由を返す
    let onDelete: (String) async -> String?

    @State private var query = ""
    @State private var reveal: SettingsVaultSite?
    @State private var confirmDelete: SettingsVaultSite?
    @State private var confirmExport = false
    @State private var exportTask: Task<Void, Never>?
    @Environment(\.scenePhase) private var scenePhase
    @State private var exported: VaultExportFile?
    @State private var message: String?
    @State private var touched: String?
    @State private var leftovers: [URL] = []

    var body: some View {
        let groups = VaultIndex.groups(sites, query: query)
        ScrollViewReader { proxy in
            List {
                if !leftovers.isEmpty {
                    VaultLeftoverRow(files: leftovers) { leftovers = VaultLeftover.find() }
                }
                ForEach(groups) { g in
                    Section {
                        ForEach(g.sites) { row($0) }
                    } header: {
                        Text(g.id).id("vault.group.\(g.id)")
                    }
                }
            }
            .listStyle(.plain)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .overlay {
                if groups.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .safeAreaInset(edge: .trailing, spacing: 0) {
                if query.isEmpty, groups.count > 1 { indexBar(groups.map(\.id), proxy: proxy) }
            }
        }
        .navigationTitle("金庫(\(sites.count)件)")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "サイト名で検索")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { confirmExport = true } label: {
                    if exportTask != nil { ProgressView() } else { Label("書き出し", systemImage: "square.and.arrow.up") }
                }
                .disabled(exportTask != nil || sites.isEmpty)
                .accessibilityIdentifier("vault.export")
            }
        }
        .vaultRevealSheet($reveal)
        .sheet(item: $exported, onDismiss: {
            VaultExportFile.removeAll()
            leftovers = VaultLeftover.find()  // アプリのフォルダへ保存した直後に知らせる
        }) { VaultSavePicker(url: $0.url) }
        .onAppear { leftovers = VaultLeftover.find() }
        .confirmationDialog("金庫の\(sites.count)件を書き出しますか", isPresented: $confirmExport, titleVisibility: .visible) {
            Button("CSV で書き出す(Face ID)") { exportTask = Task { await export() } }
        } message: {
            Text("ID・パスワード・2 段階認証の鍵が、暗号化されずにそのまま入ります。使い終わったらファイルを消してください。")
        }
        .confirmationDialog("\(confirmDelete?.site ?? "") のログイン情報を削除しますか",
                            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible) {
            Button("削除", role: .destructive) {
                if let v = confirmDelete { Task { message = await onDelete(v.site) } }
            }
        }
        .alert("できませんでした", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("閉じる", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
        // 値の画面と同じく、アプリを離れたら書き出しをやめてファイルを消す(.inactive は Face ID の最中にもなるので何もしない)
        .onChange(of: scenePhase) { _, phase in
            if VaultScenePolicy.shouldClose(phase) { stopExport() }
            if phase == .active { leftovers = VaultLeftover.find() }
        }
        .onDisappear { stopExport() }
    }

    private func row(_ v: SettingsVaultSite) -> some View {
        Button { reveal = v } label: { VaultSiteLabel(site: v) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vault.row.\(v.site)")
            .accessibilityHint("Face ID で値を表示します")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("削除", role: .destructive) { confirmDelete = v }
            }
            .contextMenu { Button("削除", role: .destructive) { confirmDelete = v } }
    }

    /// 押すか、なぞると、その見出しへ移る
    private func indexBar(_ keys: [String], proxy: ScrollViewProxy) -> some View {
        GeometryReader { geo in
            let height = min(geo.size.height, CGFloat(keys.count) * 20)
            VStack(spacing: 0) {
                ForEach(keys, id: \.self) { k in
                    Text(k)
                        .font(.system(size: 12, weight: touched == k ? .bold : .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geo.size.width, height: height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard let i = VaultIndex.slot(y: g.location.y, height: height, count: keys.count), touched != keys[i] else { return }
                        touched = keys[i]
                        proxy.scrollTo("vault.group.\(keys[i])", anchor: .top)
                    }
                    .onEnded { _ in touched = nil }
            )
            .frame(maxHeight: .infinity)
        }
        .frame(width: 28)
        .sensoryFeedback(.selection, trigger: touched) { _, new in new != nil }
        .accessibilityElement()
        .accessibilityLabel("索引")
        .accessibilityIdentifier("vault.index")
        .accessibilityHidden(UIAccessibility.isVoiceOverRunning)  // 読み上げでは見出しの移動が使える
    }

    private func export() async {
        defer { exportTask = nil }
        do {
            let csv = try await VaultAPI.exportCSV()
            try Task.checkCancellation()  // 離れた後に届いた値はファイルにしない
            exported = try VaultExportFile(csv: csv)
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            message = CSNet.message(error, fallback: "書き出せませんでした")
        }
    }

    private func stopExport() {
        exportTask?.cancel()
        exported = nil
        VaultExportFile.removeAll()
    }
}

/// 一覧の 1 行(名前と、入っている項目)
struct VaultSiteLabel: View {
    let site: SettingsVaultSite

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(site.site).foregroundStyle(.primary)
            Text("\(site.login == true ? "ID ✓" : "ID -") ・ \(site.password == true ? "PW ✓" : "PW -") ・ \(site.totp == true ? "2FA ✓" : "2FA -")\((site.history ?? 0) > 0 ? " ・ 履歴 \(site.history ?? 0)" : "")")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// 書き出した CSV。保存の画面が閉じた時・一覧やアプリを離れた時・アプリの起動時に消す。
struct VaultExportFile: Identifiable {
    let id = UUID()
    let url: URL

    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("vault-export", isDirectory: true) }

    init(csv: String) throws {
        Self.removeAll()
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        url = Self.folder.appendingPathComponent("\(VaultLeftover.exportStem).csv")
        try Data(csv.utf8).write(to: url, options: [.atomic, .completeFileProtection])
    }

    static func removeAll() { try? FileManager.default.removeItem(at: folder) }
}

/// 保存先を本人が選ぶ画面。共有の画面は、コピーで他の端末のクリップボードへ流れるので使わない。
private struct VaultSavePicker: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
