import SwiftUI

/// 金庫を書き出した CSV がアプリの「使い魔」フォルダ(書類フォルダ)に残っていないかを調べる。
/// 保存先を選ぶ画面は最初にこのフォルダを開くので、そこに保存するとパスワードが暗号化されないまま残る。
/// 消すのは本人が確認を押した時だけ(移す途中のファイルかもしれない)。ほかの CSV には触らない。
enum VaultLeftover {
    /// 書き出す時に付けるファイル名
    static let exportStem = "tsukaima-vault-passwords"
    /// 以前の版(ビルド 22)の書き出しの名前。中身の 1 行目も合う時だけ書き出しとみなす
    private static let oldStem = "passwords"
    private static let header = "Title,URL,Username,Password,Notes,OTPAuth"

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func isExport(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "csv" else { return false }
        let name = url.deletingPathExtension().lastPathComponent
        if name.hasPrefix(exportStem) { return true }
        // Apple の「パスワード」の書き出しは "Passwords.csv" なので、大文字と小文字を分けて比べる
        guard name.hasPrefix(oldStem), let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let head = (try? file.read(upToCount: header.utf8.count)) ?? Data()
        return head == Data(header.utf8)
    }

    /// 残っている書き出しを返す。見つけたファイルは iCloud などのバックアップの対象から外す(消さない)。
    static func find(in folder: URL = documents) -> [URL] {
        guard let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                                                       options: [.skipsHiddenFiles]) else { return [] }
        var found: [URL] = []
        for case var url as URL in all where isExport(url) {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            found.append(url)
        }
        return found.sorted { $0.path < $1.path }
    }

    static func delete(_ files: [URL]) {
        for url in files where isExport(url) { try? FileManager.default.removeItem(at: url) }
    }
}

/// 残っている書き出しの知らせと「削除」。ファイルがある時だけ置く。
struct VaultLeftoverRow: View {
    let files: [URL]
    /// 削除した後に、一覧を調べ直す
    let onChange: () -> Void
    @State private var confirm = false

    private var names: String { files.map(\.lastPathComponent).joined(separator: "\n") }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("パスワードの入った CSV が残っています", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityIdentifier("vault.leftover")
            Text(names).font(.caption).foregroundStyle(.secondary)
            Button(role: .destructive) { confirm = true } label: {
                Text("削除")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("vault.leftover.delete")
        }
        .confirmationDialog("この CSV を削除しますか", isPresented: $confirm, titleVisibility: .visible) {
            Button("CSV を削除する", role: .destructive) {
                VaultLeftover.delete(files)
                onChange()
            }
        } message: {
            Text("\(names)\nパスワードのアプリなどへ移し終えてから削除してください。")
        }
    }
}
