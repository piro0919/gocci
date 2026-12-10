import CoreGraphics
@preconcurrency import FileProvider
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

/// 拡張の中は外から見えない。何を訊かれて何を返したかを記録に残す。
///
/// Drive を変えたこと（作った・動かした・消した・書いた）と台帳の片付けは `notice` で書く。
/// `info` はメモリに置かれるだけで、新しい記録に押し出されると消える。ゴミ箱の片付けで
/// 16:49 に読めた 80 件が、40 分後には 0 件になっていた（2026-12-10 実測）。
/// 一覧や絵のように数の多いものは `info` のまま
let logger = Logger(subsystem: "io.kkweb.gocci", category: "fileprovider")

// Drive を「クラウドのフォルダ」として Finder に見せる拡張。
//
// これまでの作り（NFS のマウント）では、Finder から見ると普通のディスクだった。だから
// フォルダを開けばサムネイルのために中身が読まれ、読まれれば取りに行くしかなかった。
// `.DS_Store` にプレビュー切りを書いて回っていたのは、その読み込みを起こさせないための回避。
//
// こちらでは macOS に事情が伝わる。サムネイルは専用の口（`fetchThumbnails`）で訊かれ、
// 本体は読まれない。途中だけ渡す道（`fetchPartialContents`）もある。
//
// 中身の受け渡しは rclone に任せる。マウントは張らず、`rcd` で開けた口へ HTTP で頼む。
//
// 識別子は Drive の ID にしてある。道にすると名前を変えるたびに別物になってしまう。
// rclone に頼むときは道が要るので、その対応は `Ledger` が持つ。根だけ `.rootContainer`。

final class Item: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let isDirectory: Bool
    let bytes: Int64
    let modified: Date
    /// rclone に頼むときの道。識別子には出さない
    let path: String
    /// 中身が変わったかの見分け。大きさと時刻が変わっていなければ同じものとして扱う
    let signature: String

    init(id: String, path: String, isDirectory: Bool, bytes: Int64, modified: Date) {
        self.itemIdentifier = NSFileProviderItemIdentifier(id)
        self.filename = (path as NSString).lastPathComponent
        self.isDirectory = isDirectory
        self.bytes = bytes
        self.modified = modified
        self.path = path
        // 秒で丸める。理由は `RcClient.signature` に。衝突の見分けも同じ形で比べる
        self.signature = RcClient.signature(bytes: bytes, modified: modified)
    }

    /// rclone の一件から作る。識別子は呼ぶ側が決める——上げた直後は Drive の ID が
    /// 分からず、道を借りているものがある
    convenience init(id: String, path: String, entry: RcClient.Entry) {
        self.init(
            id: id, path: path, isDirectory: entry.isDirectory, bytes: entry.size,
            modified: entry.modified)
    }

    /// 親は台帳から引く。作るときに求めると、台帳を読み込んでいる最中に
    /// その台帳を引くことになる
    var parentItemIdentifier: NSFileProviderItemIdentifier {
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return .rootContainer }
        return Ledger.shared.identifier(forPath: parent) ?? .rootContainer
    }

    var contentType: UTType {
        if isDirectory { return .folder }
        let suffix = (filename as NSString).pathExtension
        return UTType(filenameExtension: suffix) ?? .data
    }

    var documentSize: NSNumber? { isDirectory ? nil : NSNumber(value: bytes) }
    var contentModificationDate: Date? { modified }
    var creationDate: Date? { modified }

    /// 何ができるか。ここで許していないことは、macOS がそもそも頼んでこない
    var capabilities: NSFileProviderItemCapabilities {
        if isDirectory {
            return [
                .allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsDeleting,
                .allowsRenaming, .allowsReparenting,
            ]
        }
        return [
            .allowsReading, .allowsWriting, .allowsDeleting, .allowsRenaming, .allowsReparenting,
        ]
    }

    /// 非推奨になった `allowsEvicting` の置き換え。
    ///
    /// 読まれたときに落としてきて、空き容量が減ったときや頼まれたときには手放してよい、
    /// という宣言。macOS では根の既定値でもある。これを宣言しないと既定は
    /// `.inherited` で、根から降りてくる方針に従う
    var contentPolicy: NSFileProviderContentPolicy { .downloadLazily }

    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(
            contentVersion: Data(signature.utf8), metadataVersion: Data(signature.utf8))
    }
}

/// マウント先そのもの
final class Root: NSObject, NSFileProviderItem {
    var itemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var filename: String { "Gocci" }
    var contentType: UTType { .folder }
    var capabilities: NSFileProviderItemCapabilities {
        [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems]
    }
    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data("1".utf8), metadataVersion: Data("1".utf8))
    }
}

/// ゴミ箱。中身は持たないが、これを返せないと macOS は先へ進まない
/// （2026-08-16 実測。失敗を返すと列挙まで辿り着かず `-2011` で止まる）
final class Trash: NSObject, NSFileProviderItem {
    var itemIdentifier: NSFileProviderItemIdentifier { .trashContainer }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var filename: String { "Trash" }
    var contentType: UTType { .folder }
    var capabilities: NSFileProviderItemCapabilities { [.allowsReading, .allowsContentEnumerating] }
    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data("1".utf8), metadataVersion: Data("1".utf8))
    }
}

/// 列挙で分かったことを覚えておく。`item()` は列挙と食い違ってはいけない。
///
/// 識別子は Drive の ID にしてある。道にすると、名前を変えるたびに識別子が変わるうえ、
/// 「識別子に機密情報を入れるな。システムログや診断ファイルに残る」という決めごとに反する
/// （`NSFileProviderItem.h` 295-299行）。ID なら名前が変わっても同じものを指し続ける。
///
/// ただし rclone に頼むときは道が要るので、ID から道を引けるようにしておく。拡張は
/// しょっちゅう起き直るので、覚えた内容は手元のディスクにも残す
/// 中の辞書はすべて `lock` の内側でしか触らない。錠を自分で持っているので Sendable を約束する
final class Ledger: @unchecked Sendable {
    static let shared = Ledger()
    private var entries: [String: Item] = [:]
    /// 消したもの。混ぜるときに蘇らせないための覚え
    private var forgotten = Set<String>()
    /// この拡張が変えたもの。書き出すのはこれだけ。値は変えた回の番号で、
    /// 書き出している最中にまた変わったものを、書き終えたからといって外さないのに使う
    private var dirty: [String: Int] = [:]
    private var generation = 0
    private let lock = NSLock()

    private var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ledger.json")
    }

    /// 最後にそのフォルダを並べた時刻。変化を見て回る先を絞るのに使う
    private var listedAt: [String: Date] = [:]

    init() { load() }

    func noteListed(_ directory: String) {
        lock.lock()
        defer { lock.unlock() }
        listedAt[directory] = Date()
    }

    /// 覚える。書き出しは `flush()` を呼んだときにまとめて行う。
    ///
    /// ここで毎回書き出すと、一覧の1件ごとに台帳を丸ごと読み直して書き直すことになる。
    /// 台帳が 17,180 件まで育った状態で 100 件のフォルダを開くと、172 万回の突き合わせと
    /// 250MB の読み書きが走り、拡張が CPU を占め続けた（2026-09-14 実測）
    func remember(_ item: Item) {
        lock.lock()
        let id = item.itemIdentifier.rawValue
        entries[id] = item
        // 一度忘れた ID でも、覚え直したなら書き出す。忘れた覚えが残っていると、
        // 書き出すたびに落とされて、次に起きた拡張からは見えなくなる
        forgotten.remove(id)
        markDirty(id)
        lock.unlock()
    }

    /// `lock` の内側で呼ぶ
    private func markDirty(_ id: String) {
        generation += 1
        dirty[id] = generation
    }

    /// 覚えたぶんを控えに書き出す。覚えた回数ではなく、ひと区切りごとに呼ぶ
    func flush() {
        save()
    }

    func recall(_ identifier: NSFileProviderItemIdentifier) -> Item? {
        lock.lock()
        defer { lock.unlock() }
        return entries[identifier.rawValue]
    }

    /// 道から識別子を引く。親を辿るのに使う
    func identifier(forPath path: String) -> NSFileProviderItemIdentifier? {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.first { $0.path == path }?.itemIdentifier
    }

    /// そのフォルダの直下として覚えているもの。変化の突き合わせに使う
    func children(of directory: String) -> [Item] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.filter {
            ($0.path as NSString).deletingLastPathComponent == directory
        }
    }

    /// 作業組に並べるもの。最近開いた場所の中身に絞る。
    ///
    /// 「最近使ったもの」を入れる場所であって、全部を入れる場所ではない
    /// （`NSFileProviderItem.h` 30-36行）
    func recent() -> [Item] {
        let directories = Set(recentDirectories())
        lock.lock()
        defer { lock.unlock() }
        return entries.values.filter {
            directories.contains(($0.path as NSString).deletingLastPathComponent)
        }
    }

    /// 変化を見て回る先。
    ///
    /// 覚えているフォルダを全部見ると、見るほどに覚えが増えて雪だるまになる
    /// （2026-08-16 実測。2周で 1159 件から 5581 件に膨らんだ）。
    /// 人が最近開いたところだけにする。閉じた場所の変化は、開き直したときに拾えばいい
    func recentDirectories(within age: TimeInterval = 1800, limit: Int = 20) -> [String] {
        lock.lock()
        defer { lock.unlock() }

        let fresh = listedAt.filter { Date().timeIntervalSince($0.value) < age }
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map(\.key)
        // 根はいつも見る。ここが一番変わる
        return Array(Set(fresh).union([""]))
    }

    /// 識別子から道を引く。rclone に頼むときは道が要る
    func path(of identifier: NSFileProviderItemIdentifier) -> String? {
        if identifier == .rootContainer { return "" }
        return recall(identifier)?.path
    }

    /// フォルダを動かしたら、中にあるものの道も付け替える。
    ///
    /// Drive はフォルダごと動かしても中身の ID を変えない。道だけが古いまま残ると、
    /// 次に中のファイルを開いたときに、もう無い場所を rclone に頼むことになる
    func rebase(from old: String, to new: String) {
        lock.lock()
        defer { lock.unlock() }
        let prefix = old + "/"
        for (id, item) in entries where item.path.hasPrefix(prefix) {
            entries[id] = Item(
                id: id, path: new + "/" + item.path.dropFirst(prefix.count),
                isDirectory: item.isDirectory, bytes: item.bytes, modified: item.modified)
            markDirty(id)
        }
        listedAt = LedgerRules.rebaseKeys(listedAt, from: old, to: new)
        needsRepair = true
    }

    /// 消えたものを忘れる。残しておくと、次に同じ ID を訊かれたときに嘘を返す
    func forget(_ identifier: NSFileProviderItemIdentifier) {
        lock.lock()
        if entries[identifier.rawValue]?.isDirectory == true { needsRepair = true }
        entries.removeValue(forKey: identifier.rawValue)
        forgotten.insert(identifier.rawValue)
        dirty.removeValue(forKey: identifier.rawValue)
        lock.unlock()
    }

    /// 見て回って一覧に無かったものを忘れる。忘れたものだけを返す。
    ///
    /// 一覧を待つあいだに動かされたものは、もう新しい道で覚え直されているので残す。
    /// 判断は `LedgerRules.isGone`
    func forgetMissing(_ items: [Item]) -> [Item] {
        lock.lock()
        defer { lock.unlock() }
        return items.filter { item in
            let id = item.itemIdentifier.rawValue
            guard LedgerRules.isGone(rememberedPath: item.path, currentPath: entries[id]?.path)
            else { return false }
            entries.removeValue(forKey: id)
            forgotten.insert(id)
            dirty.removeValue(forKey: id)
            // フォルダを忘れたら、その中の覚えは親を辿れなくなる
            if item.isDirectory { needsRepair = true }
            return true
        }
    }

    /// 親の辿れない覚えを探す必要があるか。起きたときと、忘れたり付け替えたりしたあとだけ。
    ///
    /// 29万件を見るのに 0.2 秒ほどかかる。1分ごとに見て回るたびには払わない
    private var needsRepair = true

    /// 辿るのが途切れた道のうち、Drive に確かめに行くもの。探す必要が無ければ空。
    /// 無いと確かめ終えた道は、もう訊かない
    func gapsToCheck(limit: Int, excluding settled: Set<String>) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard needsRepair else { return [] }
        let missing = LedgerRules.orphans(entries.mapValues(\.path)).missing.subtracting(settled)
        return LedgerRules.pick(missing, limit: limit)
    }

    /// 途切れた道が Drive に無いと確かめられたものだけを忘れ、その識別子を返す。
    ///
    /// そういうものは `parentItemIdentifier` が根を返すので、Finder の直下に散らばって見える。
    /// macOS には消えたと伝える。確かめられなかった途切れの下は残し、次の見回りでまた探す
    func forgetOrphans(under gone: Set<String>) -> [NSFileProviderItemIdentifier] {
        lock.lock()
        defer { lock.unlock() }
        guard needsRepair else { return [] }
        let gaps = LedgerRules.orphanGaps(entries.mapValues(\.path))
        let lost = gaps.filter { gone.contains($0.value) }.keys
        for id in lost {
            entries.removeValue(forKey: id)
            forgotten.insert(id)
            dirty.removeValue(forKey: id)
        }
        // まだ辿れないものが残っていれば、次の見回りでも探す
        needsRepair = gaps.count != lost.count
        return lost.map { NSFileProviderItemIdentifier($0) }
    }

    // MARK: - 手元に残す

    /// 書く前に、ディスクにあるものと混ぜる。
    ///
    /// 拡張は同時に何本も起きる。それぞれが自分の覚えだけを書き出すと、後から書いたほうが
    /// 先の記録を消す。実際、1000件あった控えが19件まで縮み、控えから落ちたファイルは
    /// Finder から見えなくなった。Drive には残っているのに消えたように見える
    /// （2026-08-16 実測）。
    ///
    /// 消すときは `forget` が明示的に落とすので、混ぜても消えたものが蘇ることはない。
    ///
    /// 重ねるのは、この拡張が変えたものだけ。混ぜ方は `LedgerRules.merge`
    private func save() {
        guard let url else { return }

        lock.lock()
        let written = dirty
        var mine: [String: Record] = [:]
        for id in written.keys {
            if let item = entries[id] { mine[id] = Record(item) }
        }
        let dropped = forgotten
        lock.unlock()

        guard !mine.isEmpty || !dropped.isEmpty else { return }

        let merged = LedgerRules.merge(disk: diskContents(), mine: mine, dropped: dropped)
        guard let data = try? JSONEncoder().encode(merged),
            (try? data.write(to: url, options: .atomic)) != nil
        else { return }

        // 書き終えたぶんを外す。書いている最中にまた変わったものは、次の回に書く
        lock.lock()
        for (id, stamp) in written where dirty[id] == stamp { dirty.removeValue(forKey: id) }
        forgotten.subtract(dropped)
        lock.unlock()
    }

    /// 控えの1件ぶん。ディスクに置く形は今までと同じ。
    ///
    /// `JSONSerialization` ではなく `Codable` を通すのは、前者が返す辞書の鍵が `NSString` の
    /// ままで、辞書を引くたびに1文字ずつ Unicode 正規化する最遅経路に落ちるため。
    /// 鍵は Drive の識別子で ASCII しか来ないので、正規化はまるごと無駄な仕事になる
    /// （2026-09-14 実測）
    private struct Record: Codable {
        let path: String
        let dir: Bool
        let bytes: Int64
        let modified: Double

        init(_ item: Item) {
            self.path = item.path
            self.dir = item.isDirectory
            self.bytes = item.bytes
            self.modified = item.modified.timeIntervalSince1970
        }

        /// 欠けた欄は既定で埋める。1件の綴りが古くても、控え全体を捨てずに済ませる
        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            self.path = try box.decodeIfPresent(String.self, forKey: .path) ?? ""
            self.dir = try box.decodeIfPresent(Bool.self, forKey: .dir) ?? false
            self.bytes = try box.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
            self.modified = try box.decodeIfPresent(Double.self, forKey: .modified) ?? 0
        }
    }

    private func diskContents() -> [String: Record] {
        guard let url, let data = try? Data(contentsOf: url),
            let payload = try? JSONDecoder().decode([String: Record].self, from: data)
        else { return [:] }
        return payload
    }

    private func load() {
        for (id, raw) in diskContents() where !raw.path.isEmpty {
            entries[id] = Item(
                id: id, path: raw.path, isDirectory: raw.dir, bytes: raw.bytes,
                modified: Date(timeIntervalSince1970: raw.modified))
        }
    }
}

final class Enumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let client: RcClient?

    init(_ container: NSFileProviderItemIdentifier, client: RcClient?) {
        self.container = container
        self.client = client
    }

    func invalidate() {}

    func enumerateItems(
        for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage
    ) {
        // ゴミ箱は中身を持たない
        guard container != .trashContainer else {
            observer.finishEnumerating(upTo: nil)
            return
        }

        // 作業組は「一度でも見た場所」の集まり。Drive の道ではないので、
        // そのまま rclone へ渡すと `directory not found` になる（2026-08-16 実測）。
        // ここには覚えているものを並べる。並べておかないと、変化を伝える先が無い
        if container == .workingSet {
            let known = Ledger.shared.recent()
            logger.info("作業組を並べた: \(known.count) 件")
            observer.didEnumerate(known)
            observer.finishEnumerating(upTo: nil)
            return
        }

        guard let client else {
            logger.error("rclone の口が分からない")
            observer.finishEnumeratingWithError(NSFileProviderError(.serverUnreachable))
            return
        }

        guard let base = Ledger.shared.path(of: container) else {
            logger.error("どこを並べるのか分からない")
            observer.finishEnumeratingWithError(NSFileProviderError(.noSuchItem))
            return
        }
        client.list(base) { result in
            switch result {
            case .failure(let error):
                logger.error("一覧を取れなかった: \(error.localizedDescription, privacy: .public)")
                observer.finishEnumeratingWithError(providerError(for: error))
            case .success(let entries):
                let items = entries.map { entry -> Item in
                    let path = base.isEmpty ? entry.name : "\(base)/\(entry.name)"
                    let item = Item(
                        id: entry.id, path: path, isDirectory: entry.isDirectory,
                        bytes: entry.size, modified: entry.modified)
                    Ledger.shared.remember(item)
                    return item
                }
                Ledger.shared.noteListed(base)
                Ledger.shared.flush()
                logger.info("並べた: \(base, privacy: .public) の \(items.count) 件")
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            }
        }
    }

    /// Drive 側で変わったものを伝える。
    ///
    /// Drive に「前回から何が変わったか」を訊く道は rclone に無い。なので、今の一覧を取って
    /// 手元の覚えと突き合わせる。増えた・変わった・消えたを、それぞれ macOS に渡す。
    ///
    /// 呼ばれるのは、アプリが `signalEnumerator` で「見直して」と言ったときと、
    /// macOS が自分の都合で確かめたいとき
    /// 覚えているフォルダを順に見て回り、変わっていたものをまとめて伝える。
    ///
    /// Drive に「前回から何が変わったか」を訊く道は rclone に無いので、こうするしかない。
    /// 数が増えると重くなるが、見に行くのは1分に1回で、しかも一覧だけ
    private func sweepForChanges(
        client: RcClient, observer: NSFileProviderChangeObserver, anchor: NSFileProviderSyncAnchor
    ) {
        let directories = Ledger.shared.recentDirectories()
        let group = DispatchGroup()
        let harvest = Harvest()

        for base in directories {
            group.enter()
            let remembered = Ledger.shared.children(of: base)

            client.list(base) { result in
                defer { group.leave() }
                guard case .success(let entries) = result else { return }

                var seen = Set<String>()
                var mine: [Item] = []

                for entry in entries {
                    let path = base.isEmpty ? entry.name : "\(base)/\(entry.name)"
                    seen.insert(entry.id)

                    let item = Item(
                        id: entry.id, path: path, isDirectory: entry.isDirectory,
                        bytes: entry.size, modified: entry.modified)

                    if let known = remembered.first(where: {
                        $0.itemIdentifier.rawValue == entry.id
                    }), known.signature == item.signature, known.path == item.path {
                        continue
                    }
                    Ledger.shared.remember(item)
                    mine.append(item)
                }

                let missing = Ledger.shared.forgetMissing(
                    remembered.filter { !seen.contains($0.itemIdentifier.rawValue) })
                Ledger.shared.flush()

                harvest.add(changed: mine, gone: missing.map(\.itemIdentifier))
            }
        }

        group.notify(queue: .global()) {
            // 見て回ったついでに、親の辿れない覚えを治す。治らないものは消えたと伝える
            repairLedger(client: client) { healed, orphans in
                let (found, missing) = harvest.result
                let changed = found + healed
                let gone = missing + orphans
                if !changed.isEmpty { observer.didUpdate(changed) }
                if !gone.isEmpty { observer.didDeleteItems(withIdentifiers: gone) }
                if !changed.isEmpty || !gone.isEmpty {
                    logger.info("見て回った: 更新 \(changed.count) / 消えた \(gone.count)")
                }
                observer.finishEnumeratingChanges(
                    upTo: NSFileProviderSyncAnchor(Data(String(Date().timeIntervalSince1970).utf8)),
                    moreComing: false)
            }
        }
    }

    func enumerateChanges(
        for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor
    ) {
        guard container != .trashContainer, let client else {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            return
        }

        // 作業組で訊かれたら、覚えているフォルダを順に見て回る
        if container == .workingSet {
            sweepForChanges(client: client, observer: observer, anchor: anchor)
            return
        }

        guard let base = Ledger.shared.path(of: container) else {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            return
        }

        logger.info("変化を訊かれた: \(base, privacy: .public)")
        let remembered = Ledger.shared.children(of: base)

        client.list(base) { result in
            guard case .success(let entries) = result else {
                // 訊けなかっただけで、変わっていないとは限らない。次に持ち越す
                observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
                return
            }

            var changed: [Item] = []
            var seen = Set<String>()

            for entry in entries {
                let path = base.isEmpty ? entry.name : "\(base)/\(entry.name)"
                seen.insert(entry.id)

                let item = Item(
                    id: entry.id, path: path, isDirectory: entry.isDirectory,
                    bytes: entry.size, modified: entry.modified)

                // 中身も名前も変わっていなければ、伝える必要がない
                if let known = remembered.first(where: { $0.itemIdentifier.rawValue == entry.id }),
                    known.signature == item.signature, known.path == item.path
                {
                    continue
                }
                Ledger.shared.remember(item)
                changed.append(item)
            }

            let gone = Ledger.shared.forgetMissing(
                remembered.filter { !seen.contains($0.itemIdentifier.rawValue) })
            Ledger.shared.flush()

            if !changed.isEmpty { observer.didUpdate(changed) }
            if !gone.isEmpty { observer.didDeleteItems(withIdentifiers: gone.map(\.itemIdentifier)) }

            if !changed.isEmpty || !gone.isEmpty {
                logger.notice(
                    "変わっていた: \(base, privacy: .public) で 更新 \(changed.count) / 消えた \(gone.count)")
            }
            observer.finishEnumeratingChanges(
                upTo: NSFileProviderSyncAnchor(Data(String(Date().timeIntervalSince1970).utf8)),
                moreComing: false)
        }
    }

    /// 今どこまで見たか。ここが変わらないと、macOS は変化を訊きに来ない
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(
            NSFileProviderSyncAnchor(Data(String(Date().timeIntervalSince1970).utf8)))
    }
}

final class GocciFileProvider: NSObject, NSFileProviderReplicatedExtension {
    /// 訊かれるたびに控えを読み直す。
    ///
    /// 起きたときに1回だけ読む作りにしていたら、繋ぐ前に起こされた拡張が
    /// 「口が分からない」と言い続けた。合言葉は繋ぎ直すたびに変わるので、
    /// 覚え込ませずに毎回読むほうが素直
    private var client: RcClient? {
        RcEndpoint.read().map(RcClient.init(connection:))
    }

    required init(domain: NSFileProviderDomain) {
        super.init()
        Self.myDomain = domain
        logger.info("拡張が起きた: \(domain.identifier.rawValue, privacy: .public)")
    }

    func invalidate() {}

    func item(
        for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        switch identifier {
        case .rootContainer:
            completionHandler(Root(), nil)
        case .trashContainer:
            completionHandler(Trash(), nil)
        default:
            if let known = Ledger.shared.recall(identifier) {
                completionHandler(known, nil)
            } else {
                // 台帳は拡張が起き直すと空になる。訊かれたものが無ければ、
                // 親を並べ直して探す。macOS は前に見たものを覚えていて、
                // こちらが忘れていても平気で訊いてくる
                find(identifier, completion: completionHandler)
            }
        }
        return Progress()
    }

    /// 台帳を先に見て、無ければ親を並べ直して探す。
    ///
    /// macOS は前に見たものを覚えていて、列挙を挟まずに訊いてくることがある。
    /// 絵を頼まれるときがまさにそれで、台帳だけを見ていると必ず空振りする
    func resolve(
        _ identifier: NSFileProviderItemIdentifier, completion: @escaping (Item?) -> Void
    ) {
        if let known = Ledger.shared.recall(identifier) {
            completion(known)
            return
        }
        find(identifier) { item, _ in completion(item as? Item) }
    }

    /// 親フォルダを並べ直して、その中から探す
    private func find(
        _ identifier: NSFileProviderItemIdentifier,
        completion: @escaping (NSFileProviderItem?, Error?) -> Void
    ) {
        guard let client else {
            completion(nil, NSFileProviderError(.serverUnreachable))
            return
        }

        guard let path = Ledger.shared.path(of: identifier) else {
            // 道を知らないものは探しようがない。macOS には「無い」と答える
            completion(nil, NSFileProviderError(.noSuchItem))
            return
        }
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent

        client.list(parent) { result in
            guard case .success(let entries) = result,
                let found = entries.first(where: { $0.name == name })
            else {
                completion(nil, NSFileProviderError(.noSuchItem))
                return
            }

            let item = Item(
                id: found.id, path: path, isDirectory: found.isDirectory, bytes: found.size,
                modified: found.modified)
            Ledger.shared.remember(item)
            Ledger.shared.flush()
            completion(item, nil)
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?, request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        guard let client, let item = Ledger.shared.recall(itemIdentifier) else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return progress
        }

        // 渡すファイルは、見える場所と同じボリュームの、拡張が自分で作ったものであること。
        // 手元の一時置き場に作ると外付けのとき別のボリュームになって `POSIX 2` で断られ、
        // rclone に書かせると `operation not permitted` で弾かれる（2026-08-17 実測）
        let handoff = Self.scratchDirectory()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = handoff.appendingPathComponent(item.filename)
        do {
            try FileManager.default.createDirectory(at: handoff, withIntermediateDirectories: true)
        } catch {
            logger.error(
                """
                渡す場所を作れなかった: \(error.localizedDescription, privacy: .public) \
                （\(handoff.path, privacy: .public)）
                """)
            completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))
            return progress
        }

        // 円の目盛りはバイト。1 のままだと、動かずに最後だけ埋まる
        progress.totalUnitCount = max(item.bytes, 1)
        progress.kind = .file
        progress.fileOperationKind = .downloading

        client.download(path: item.path, to: destination, reporting: progress) { result in
            switch result {
            case .failure(let error):
                logger.error("取れなかった: \(error.localizedDescription, privacy: .public)")
                try? FileManager.default.removeItem(at: handoff)
                completionHandler(nil, nil, providerError(for: error))
            case .success:
                logger.info("渡した: \(item.filename, privacy: .public)")
                completionHandler(destination, item, nil)
            }
        }
        return progress
    }

    // MARK: - 書き込み

    func createItem(
        basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
        options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        // ゴミ箱まわりは素通しにする。Drive には作らず、頼まれた通りを返しておく。
        //
        // ここで断ると、macOS は `-2011「同期は有効になっていません」` を出し続け、
        // 列挙まで辿り着かない。macOS はゴミ箱そのもの（`.Trash`）を根の下に作ろうとするので、
        // 「ゴミ箱の下か」だけを見ていると取りこぼす（2026-08-17 実測）
        if itemTemplate.parentItemIdentifier == .trashContainer
            || itemTemplate.itemIdentifier == .trashContainer
            || itemTemplate.filename == ".Trash"
        {
            completionHandler(itemTemplate, [], false, nil)
            return progress
        }

        // 外付けに置くと、macOS はドメインの入れ物そのもの（`Gocci-Gocci`）を
        // 「ディスクにあって Drive に無いもの」と見なし、根の下へ作ろうとする。
        // 断ると `-2011` を出し続けて列挙まで進まないので、受けたことにして Drive には作らない
        // （2026-08-17 実測）
        if itemTemplate.parentItemIdentifier == .rootContainer,
            itemTemplate.filename.hasPrefix("Gocci-")
        {
            logger.notice("入れ物そのものは作らない: \(itemTemplate.filename, privacy: .public)")
            completionHandler(itemTemplate, [], false, nil)
            return progress
        }

        guard let client else {
            completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            return progress
        }

        let name = itemTemplate.filename
        let parentPath = Ledger.shared.path(of: itemTemplate.parentItemIdentifier)
        // 親を知らないまま作ると、Drive の根に作ってしまう。断れば macOS は親から頼み直す
        guard
            case .path(let path) = LedgerRules.destination(
                intoTrash: false, parentPath: parentPath, name: name),
            let parent = parentPath
        else {
            logger.error("親を知らないので作らない: \(name, privacy: .public)")
            completionHandler(
                nil, [], false,
                NSError.fileProviderErrorForNonExistentItem(
                    withIdentifier: itemTemplate.parentItemIdentifier))
            return progress
        }
        let isDirectory = itemTemplate.contentType == .folder

        /// 上げ終えたら、こちらの覚えも新しくして返す。
        ///
        /// 大きさと時刻は Drive に訊き直す。手元の時刻のままだと、Drive が付けた時刻と
        /// 秒がずれて、次に書き換えたときに別の端末で変えられたと見誤る
        let settle: @Sendable (Int64) -> Void = { bytes in
            client.stat(path) { result in
                // ID は Drive に訊き直した答えから取る。道を仮の ID にすると、次に並べ直したときに
                // 本物の ID へ入れ替わるが、macOS はそのあとも仮の ID で頼んでくる。
                // すぐ動かすと「無い」と断ることになり、macOS は移動を元に戻して、中身を
                // 「sub 2」のように改名した（2026-11-27 実測）。
                // 訊き直せなかったときだけ道を借りる
                let item: Item
                if case .success(let entry?) = result {
                    item = Item(
                        id: LedgerRules.createdIdentifier(driveID: entry.id, name: entry.name, path: path),
                        path: path, entry: entry)
                } else {
                    item = Item(
                        id: path, path: path, isDirectory: isDirectory, bytes: bytes,
                        modified: itemTemplate.contentModificationDate.flatMap { $0 } ?? Date())
                }
                Ledger.shared.remember(item)
                Ledger.shared.flush()
                logger.notice("作った: \(path, privacy: .public)")
                progress.completedUnitCount = 1
                completionHandler(item, [], false, nil)
            }
        }

        let refuse: @Sendable (Error) -> Void = { error in
            logger.error("作れなかった: \(path, privacy: .public) \(error.localizedDescription, privacy: .public)")
            progress.completedUnitCount = 1
            completionHandler(nil, [], false, providerError(for: error))
        }

        let create: @Sendable () -> Void = {
            if isDirectory {
                client.makeDirectory(path: path) { result in
                    switch result {
                    case .success: settle(0)
                    case .failure(let error): refuse(error)
                    }
                }
            } else {
                guard let url else {
                    completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                    return
                }
                let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                client.upload(local: url, named: name, toDirectory: parent) { result in
                    switch result {
                    case .success: settle(bytes)
                    case .failure(let error): refuse(error)
                    }
                }
            }
        }

        // 同じ名前が Drive に既にあるなら作らない。rclone は黙って上書きし（ファイル）、
        // 黙って相乗りする（フォルダ）。どちらも、まだ手元に降りてきていない誰かの
        // ファイルを潰す。断れば macOS が手元の名前を変えて頼み直してくる。
        // `mayAlreadyExist` は macOS が「前に作ったはず」と言って頼み直すときで、確かめない
        if options.contains(.mayAlreadyExist) {
            create()
            return progress
        }
        client.stat(path) { result in
            switch result {
            case .failure(let error):
                refuse(error)
            case .success(let existing?):
                logger.notice("同じ名前が既にある: \(path, privacy: .public)")
                progress.completedUnitCount = 1
                let id = Ledger.shared.identifier(forPath: path)?.rawValue ?? existing.id
                completionHandler(
                    nil, [], false,
                    NSError.fileProviderErrorForCollision(with: Item(id: id, path: path, entry: existing)))
            case .success(nil):
                create()
            }
        }
        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields, contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        guard let client else {
            completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            return progress
        }

        guard let path = Ledger.shared.path(of: item.itemIdentifier) else {
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return progress
        }

        // 名前が変わった、あるいは別のフォルダへ移された。Drive では同じ操作になる
        if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
            let destination: String
            switch LedgerRules.destination(
                intoTrash: item.parentItemIdentifier == .trashContainer,
                parentPath: Ledger.shared.path(of: item.parentItemIdentifier),
                name: item.filename)
            {
            case .path(let resolved):
                destination = resolved
            case .trash:
                // ゴミ箱へ入れられた。Drive では消す（Drive のゴミ箱へ行く）。
                // ゴミ箱は台帳に無いので、以前は親の道が空になり、Drive の根へ動かしていた
                // （2026-12-01〜09。外付けの `Gocci-Gocci/` の直下に約 565 件）。
                // 結果の項目を nil で返すと、macOS は手元からも消す
                Self.remove(item.itemIdentifier, base: version.contentVersion, client: client) { outcome in
                    progress.completedUnitCount = 1
                    switch outcome {
                    case .gone:
                        logger.notice("ゴミ箱へ入れたので Drive から消した: \(path, privacy: .public)")
                        completionHandler(nil, [], false, nil)
                    case .kept(let remote):
                        // 別の端末で書き換えられていた。Drive の版を元の場所に戻させる
                        completionHandler(remote, [], true, nil)
                    case .failed(let error):
                        completionHandler(nil, [], false, error)
                    }
                }
                return progress
            case .unknownParent:
                // 知らない親へは動かさない。空の道として扱うと Drive の根へ動く
                logger.error("行き先の親を知らないので動かさない: \(path, privacy: .public)")
                completionHandler(
                    nil, [], false,
                    NSError.fileProviderErrorForNonExistentItem(withIdentifier: item.parentItemIdentifier))
                return progress
            }

            guard destination != path else {
                completionHandler(item, [], false, nil)
                return progress
            }

            // 種別は控えを信じる。macOS が渡してくる `item` の contentType は
            // 当てにならないことがあるので、控えに無いときだけ使う
            let isDirectory =
                Ledger.shared.recall(item.itemIdentifier)?.isDirectory ?? (item.contentType == .folder)
            let identifier = item.itemIdentifier.rawValue
            let fallbackBytes = item.documentSize.flatMap { $0 }?.int64Value ?? 0
            let fallbackModified = item.contentModificationDate.flatMap { $0 } ?? Date()

            let fail: @Sendable (Error) -> Void = { error in
                progress.completedUnitCount = 1
                logger.error(
                    "動かせなかった: \(path, privacy: .public) \(error.localizedDescription, privacy: .public)")
                completionHandler(nil, [], false, providerError(for: error))
            }

            let settle: @Sendable () -> Void = {
                client.stat(destination) { result in
                    progress.completedUnitCount = 1
                    let moved: Item
                    if case .success(let entry?) = result {
                        moved = Item(id: identifier, path: destination, entry: entry)
                    } else {
                        moved = Item(
                            id: identifier, path: destination, isDirectory: isDirectory,
                            bytes: fallbackBytes, modified: fallbackModified)
                    }
                    Ledger.shared.remember(moved)
                    if isDirectory { Ledger.shared.rebase(from: path, to: destination) }
                    Ledger.shared.flush()
                    logger.notice("動かした: \(path, privacy: .public) → \(destination, privacy: .public)")
                    completionHandler(moved, [], false, nil)
                }
            }

            let move: @Sendable () -> Void = {
                client.move(from: path, to: destination, isDirectory: isDirectory) { result in
                    switch result {
                    case .failure(let error):
                        fail(error)
                    case .success:
                        // フォルダごと動かせない相手だと、中身を運んだあとに空の
                        // 元フォルダが残る。消せなければそれまで（中身が残っているなど）
                        guard isDirectory else { return settle() }
                        // rclone は古い道を、動かした先のフォルダとして覚えたままでいる。
                        // 捨てずに消しに行くと、動かした先の空のフォルダを消しかねない
                        // （2026-11-27 実測。動かした数分後も古い道で一覧が通った）
                        client.clearCache { cleared in
                            guard cleared else { return settle() }
                            client.removeDirectory(path: path) { _ in settle() }
                        }
                    }
                }
            }

            // 行き先に同じ名前があれば断る。rclone はファイルなら黙って上書きし、
            // フォルダなら黙って中身を混ぜる。断れば macOS が名前を変えて頼み直してくる。
            // 大文字と小文字だけの改名は、同じものを見つけてしまうので確かめない
            if destination.lowercased() == path.lowercased() {
                move()
                return progress
            }
            client.stat(destination) { result in
                switch result {
                case .failure(let error):
                    fail(error)
                case .success(let existing?):
                    progress.completedUnitCount = 1
                    logger.notice("行き先に同じ名前がある: \(destination, privacy: .public)")
                    let id = Ledger.shared.identifier(forPath: destination)?.rawValue ?? existing.id
                    completionHandler(
                        nil, [], false,
                        NSError.fileProviderErrorForCollision(
                            with: Item(id: id, path: destination, entry: existing)))
                case .success(nil):
                    move()
                }
            }
            return progress
        }

        // 中身が書き換えられた
        guard changedFields.contains(.contents), let newContents else {
            completionHandler(item, [], false, nil)
            return progress
        }

        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let identifier = item.itemIdentifier.rawValue
        let base = version.contentVersion
        let bytes =
            (try? newContents.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        let fail: @Sendable (String, Error) -> Void = { what, error in
            progress.completedUnitCount = 1
            logger.error(
                "\(what, privacy: .public): \(path, privacy: .public) \(error.localizedDescription, privacy: .public)")
            completionHandler(nil, [], false, providerError(for: error))
        }

        // 上げる前に Drive の今を見る。手元が元にした版と違えば、別の端末で書き換えられている。
        //
        // そのときは上書きしない。手元の中身は `名前 (conflict 日時).拡張子` として隣に上げ、
        // 元の名前には Drive の版を返して、macOS に取り直させる。どちらの書き換えも消えない。
        // 新しいファイルは、次に見て回ったときに Finder に現れる
        client.stat(path) { result in
            let current: RcClient.Entry?
            switch result {
            case .failure(let error): return fail("今の版を確かめられなかった", error)
            case .success(let entry): current = entry
            }

            if let current, RcClient.hasConflict(base: base, current: current) {
                let copy = RcClient.conflictName(for: name, at: Date())
                client.upload(local: newContents, named: copy, toDirectory: parent) { result in
                    if case .failure(let error) = result {
                        return fail("衝突した中身を逃がせなかった", error)
                    }
                    progress.completedUnitCount = 1
                    let remote = Item(id: identifier, path: path, entry: current)
                    Ledger.shared.remember(remote)
                    Ledger.shared.flush()
                    logger.notice(
                        "別の端末で変わっていた: \(path, privacy: .public) の手元の中身を \(copy, privacy: .public) に上げた")
                    Self.askForSweep()
                    completionHandler(remote, [], true, nil)
                }
                return
            }

            client.upload(local: newContents, named: name, toDirectory: parent) { result in
                if case .failure(let error) = result { return fail("書けなかった", error) }

                // 版は Drive に訊き直す。手元の時刻で作ると、次の書き換えで食い違いと見誤る
                client.stat(path) { result in
                    progress.completedUnitCount = 1
                    let updated: Item
                    if case .success(let entry?) = result {
                        updated = Item(id: identifier, path: path, entry: entry)
                    } else {
                        updated = Item(
                            id: identifier, path: path, isDirectory: false, bytes: bytes, modified: Date())
                    }
                    Ledger.shared.remember(updated)
                    Ledger.shared.flush()
                    logger.notice("書いた: \(path, privacy: .public)")
                    completionHandler(updated, [], false, nil)
                }
            }
        }
        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        guard let client else {
            completionHandler(NSFileProviderError(.serverUnreachable))
            return progress
        }

        Self.remove(identifier, base: version.contentVersion, client: client) { outcome in
            progress.completedUnitCount = 1
            switch outcome {
            case .gone: completionHandler(nil)
            case .kept(let remote): completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: remote))
            case .failed(let error): completionHandler(error)
            }
        }
        return progress
    }

    /// Drive から消した結果
    enum Removal {
        /// 消した、あるいは既に無かった
        case gone
        /// 別の端末で書き換えられていたので消さなかった。Drive の今の版
        case kept(Item)
        /// 消せなかった。macOS へ返す形にしてある
        case failed(Error)
    }

    /// Drive から消す。`deleteItem` と、ゴミ箱へ入れる `modifyItem` が通る。
    ///
    /// rclone は Drive では既定でゴミ箱へ送る（`--drive-use-trash`、既定で true）。
    /// 設定で変えていなければ、ここで消したものは Drive のゴミ箱から戻せる
    private static func remove(
        _ identifier: NSFileProviderItemIdentifier, base: Data, client: RcClient,
        completion: @escaping @Sendable (Removal) -> Void
    ) {
        guard let known = Ledger.shared.recall(identifier) else {
            // 知らないものは、こちらから見れば既に無い
            completion(.gone)
            return
        }
        let path = known.path
        let isDirectory = known.isDirectory

        let finish: @Sendable (Result<Void, Error>) -> Void = { result in
            switch result {
            case .failure(let error) where RcClient.classify(error) == .notFound:
                // 向こうで先に消えていた。消したかったものが無いのだから、それで済んでいる
                Ledger.shared.forget(identifier)
                Ledger.shared.flush()
                logger.notice("既に無かった: \(path, privacy: .public)")
                completion(.gone)
            case .failure(let error):
                logger.error("消せなかった: \(path, privacy: .public) \(error.localizedDescription, privacy: .public)")
                completion(.failed(providerError(for: error)))
            case .success:
                Ledger.shared.forget(identifier)
                Ledger.shared.flush()
                logger.notice("消した: \(path, privacy: .public)")
                completion(.gone)
            }
        }

        // フォルダは中身ごと。
        // フォルダの版は比べない。Drive のフォルダの時刻は中身の出入りでも動くので、
        // 比べると消せないフォルダばかりになる
        if isDirectory {
            client.purge(path: path, completion: finish)
            return
        }

        // 別の端末で書き換えられていたら消さない。断れば macOS は Drive の版で
        // 手元に戻す。消すのは、それを見た人がもう一度消したとき
        client.stat(path) { result in
            switch result {
            case .failure(let error):
                finish(.failure(error))
            case .success(nil):
                finish(.success(()))
            case .success(let current?):
                guard RcClient.hasConflict(base: base, current: current) else {
                    return client.deleteFile(path: path, completion: finish)
                }
                let remote = Item(id: identifier.rawValue, path: path, entry: current)
                Ledger.shared.remember(remote)
                Ledger.shared.flush()
                logger.notice("別の端末で変わっていたので消さない: \(path, privacy: .public)")
                completion(.kept(remote))
            }
        }
    }

    /// 作業組を見直すよう頼む。衝突で逃がした新しいファイルを、次の定期の見回りを
    /// 待たずに Finder へ出すため
    private static func askForSweep() {
        guard let domain = myDomain, let manager = NSFileProviderManager(for: domain) else { return }
        manager.signalEnumerator(for: .workingSet) { error in
            if let error {
                logger.error("見直しを頼めなかった: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        Enumerator(containerItemIdentifier, client: client)
    }
}

// MARK: - 右クリックの項目

// File Provider の下では、Finder 拡張のメニューは出ない。両方を同時に持つこともできない
// （Apple の開発者フォーラム 718381・736725）。出したい項目は拡張の Info.plist に
// `NSExtensionFileProviderActions` として書き、ここで受ける。
//
// iCloud Drive の「ダウンロードを削除」は Apple の内製で、こちらには降りてこない。
// 同じことをしたければ自分で足す

extension GocciFileProvider: NSFileProviderCustomAction {
    /// `@objc` を付ける。付けないと macOS からは実装が見えず、メニューは出るのに
    /// 押しても何も起きない（2026-08-17 実測）
    @objc func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))

        guard actionIdentifier.rawValue == "io.kkweb.gocci.evict" else {
            completionHandler(NSFileProviderError(.noSuchItem))
            return progress
        }

        // 実体を捨てるのは macOS の受け持ち。こちらは頼むだけ。
        //
        // 繋ぎの名前は決め打ちにできない。外付けに置くと起動のたびに変わるので、
        // `"gocci"` で作った繋ぎに頼んでも何も起きず、しかも黙って成功して見える
        // （2026-08-17 実測）。自分が起こされたときの繋ぎを使う
        guard let domain = Self.myDomain, let manager = NSFileProviderManager(for: domain) else {
            logger.error("どの繋ぎとして動いているのか分からないので、手元から消せない")
            completionHandler(NSFileProviderError(.serverUnreachable))
            return progress
        }

        let group = DispatchGroup()
        for identifier in itemIdentifiers {
            group.enter()
            manager.evictItem(identifier: identifier) { error in
                // 実体を持っていないものを頼まれることがある。捨てるものが無いだけなので、
                // 失敗として扱わない
                if let error, (error as NSError).code != NSFileProviderError.nonEvictable.rawValue {
                    logger.error(
                        "手元から消せなかった: \(String(describing: error), privacy: .public)")
                }
                progress.completedUnitCount += 1
                group.leave()
            }
        }

        let count = itemIdentifiers.count
        group.notify(queue: .global()) {
            logger.notice("手元から消した: \(count) 件")
            completionHandler(nil)
        }
        return progress
    }
}

// MARK: - 途中だけ取る

// 丸ごと落とさずに、読まれている辺りだけを渡す。10GB の動画を開いても、そこだけで済む。
//
// 決まりごとは3つ（`NSFileProviderReplicatedExtension.h` 1219行から）。
//
// - 渡す範囲は、頼まれた範囲を覆っていて、指定された単位の倍数に揃っていること
// - 取った中身は、ファイルの中の同じ位置に置くこと。手前は穴のままでよい
// - ファイルの大きさは、渡した範囲の終わりまであれば足りる

extension GocciFileProvider: NSFileProviderPartialContentFetching {
    /// 一度に取りに行く最小の量。これより小さく頼まれても、この分は取っておく
    private static let readAhead = 8 << 20

    func fetchPartialContents(
        for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
        request: NSFileProviderRequest, minimalRange requestedRange: NSRange,
        aligningTo alignment: Int, options: NSFileProviderFetchContentsOptions = [],
        completionHandler:
            @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        resolve(itemIdentifier) { [weak self] item in
            guard let self, let client = self.client, let item else {
                completionHandler(nil, nil, NSRange(), [], NSFileProviderError(.noSuchItem))
                return
            }

            // 頼まれた範囲を覆うように、指定された単位へ広げる。
            //
            // 頼まれた分ちょうどを返すと、頭から読むだけで往復が何百回にもなる。macOS が
            // 訊いてくるのは 16KB ずつで、しかも一度取るたびに間を置かれるので、9MB の
            // ファイルに18分かかった（2026-08-17 実測）。先を多めに取っておく
            let start = (requestedRange.location / alignment) * alignment
            let wanted = max(
                requestedRange.location + requestedRange.length - start, Self.readAhead)
            let end = min(
                Int(item.bytes), start + ((wanted + alignment - 1) / alignment) * alignment)
            let length = max(0, end - start)

            guard length > 0 else {
                completionHandler(nil, nil, NSRange(), [], NSFileProviderError(.noSuchItem))
                return
            }

            client.fetchRange(
                path: item.path, offset: Int64(start), length: Int64(length)
            ) { result in
                progress.completedUnitCount = 1

                switch result {
                case .failure(let error):
                    logger.error(
                        "途中を取れなかった: \(error.localizedDescription, privacy: .public)")
                    completionHandler(nil, nil, NSRange(), [], providerError(for: error))

                case .success(let data):
                    guard
                        let file = Self.place(
                            data, at: start, of: item, identifier: itemIdentifier)
                    else {
                        completionHandler(
                            nil, nil, NSRange(), [], NSFileProviderError(.noSuchItem))
                        return
                    }

                    let fetched = NSRange(location: start, length: data.count)
                    logger.info(
                        "途中を渡した: \(item.filename, privacy: .public) の \(start) から \(data.count) バイト")
                    completionHandler(file, item, fetched, [], nil)
                }
            }
        }
        return progress
    }

    /// 取った中身を、ファイルの中の同じ位置へ置く。手前は穴のままにする
    private static func place(
        _ data: Data, at offset: Int, of item: Item, identifier: NSFileProviderItemIdentifier
    ) -> URL? {
        // 渡すファイルは、人から見える場所と同じボリュームに置く決まり
        // （`NSFileProviderReplicatedExtension.h` 1240行）。手元の一時置き場に作ると、
        // 外付けに置いたときに別のボリュームになり、受け取ってもらえない（2026-08-17 実測）
        let directory = scratchDirectory()
            .appendingPathComponent("part-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let file = directory.appendingPathComponent(item.filename)
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
            let handle = try? FileHandle(forWritingTo: file)
        else { return nil }
        defer { try? handle.close() }

        // 頭から書かずに位置を飛ばす。飛ばした分は穴になり、場所も食わない
        try? handle.seek(toOffset: UInt64(offset))
        try? handle.write(contentsOf: data)
        return file
    }
}

// MARK: - サムネイル

// これまでは Finder が勝手に中身を読んでいた。ここでは macOS が「この絵をくれ」と訊きに来る。
// 訊かれた側が、渡すか渡さないかを決められる。断っても本体は読まれない。
//
// Drive はサムネイルの絵を持っているが、rclone の一覧には出てこない（2026-08-16 に確認。
// `metadata` を付けても `thumbnailLink` は返らない）。なので、こちらで作る。
//
// 作るために本体を落とすのでは元の木阿弥なので、小さい絵だけに限る。動画や大きな素材は
// 断る。断ると macOS は書類の種類に応じた絵を出す。
//
// 返した絵は macOS が保管する。`itemVersion.contentVersion` が変わるまで訊かれない

extension GocciFileProvider: NSFileProviderThumbnailing {
    /// これより大きいものは作らない。落とす量が見合わない
    private static let thumbnailLimit: Int64 = 20_000_000

    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        let group = DispatchGroup()
        logger.info("絵を訊かれた: \(itemIdentifiers.count) 件")

        for identifier in itemIdentifiers {
            group.enter()

            /// 「絵は無い」と答える。これは失敗ではない。macOS は書類の種類に応じた絵を出す
            let giveUp = {
                perThumbnailCompletionHandler(identifier, nil, nil)
                progress.completedUnitCount += 1
                group.leave()
            }

            resolve(identifier) { [weak self] item in
                guard let self, let client = self.client, let item,
                    !item.isDirectory, item.bytes <= Self.thumbnailLimit,
                    item.contentType.conforms(to: .image)
                else { return giveUp() }

                let scratch = FileManager.default.temporaryDirectory
                    .appendingPathComponent("thumb-\(UUID().uuidString)")

                client.copy(path: item.path, to: scratch) { result in
                    defer { try? FileManager.default.removeItem(at: scratch) }

                    guard case .success = result else { return giveUp() }

                    let art = Self.shrink(scratch, to: size)
                    logger.info(
                        "絵を返した: \(item.filename, privacy: .public)（\(art?.count ?? 0) バイト）")
                    perThumbnailCompletionHandler(identifier, art, nil)
                    progress.completedUnitCount += 1
                    group.leave()
                }
            }
        }

        group.notify(queue: .global()) { completionHandler(nil) }
        return progress
    }

    /// 渡すものを一時的に置く場所。macOS が指すところを使う
    /// 自分がどの繋ぎとして起こされたか。外付けだと識別子が毎回変わるので、
    /// 決め打ちでは自分を見つけられない
    nonisolated(unsafe) static var myDomain: NSFileProviderDomain?

    static func scratchDirectory() -> URL {
        if let domain = myDomain, let manager = NSFileProviderManager(for: domain),
            let url = try? manager.temporaryDirectoryURL()
        {
            return url
        }
        return FileManager.default.temporaryDirectory
    }

    /// 絵を縮める。元の絵は開かずに、ImageIO に縮小だけ頼む
    private static func shrink(_ url: URL, to size: CGSize) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(size.width, size.height)),
        ]
        guard
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
            let data = CFDataCreateMutable(nil, 0),
            let target = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
        else { return nil }

        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { return nil }
        return data as Data
    }
}

/// 親の辿れない覚えを治す。
///
/// 辿るのが途切れた道を Drive に確かめ、あればフォルダとして覚え直す。治すと一段上で
/// また途切れていることがあるので、数回まで繰り返す。Drive に無いと分かった道の下だけを
/// 忘れて返す。訊けなかった道（Drive が混んで断った、数の上限を超えた）の下は残す。
/// フォルダを動かしたあと、動かした先のフォルダだけが台帳から落ちていた。中身の道は
/// 正しいので、忘れて伝え直すより、親を覚え直すほうが Finder の見た目を崩さない
/// （2026-11-27 実測。落ちたのは7件、その下の正しい覚えは 13 万件）
func repairLedger(
    client: RcClient, round: Int = 0, gone: Set<String> = [],
    completion: @escaping @Sendable (_ healed: [Item], _ orphans: [NSFileProviderItemIdentifier]) -> Void
) {
    let gaps = round < 4 ? Ledger.shared.gapsToCheck(limit: 50, excluding: gone) : []
    guard !gaps.isEmpty else {
        let orphans = Ledger.shared.forgetOrphans(under: gone)
        if !orphans.isEmpty {
            Ledger.shared.flush()
            logger.notice("親の辿れない覚えを片付けた: \(orphans.count) 件")
        }
        return completion([], orphans)
    }

    let group = DispatchGroup()
    let healed = Harvest()
    let absent = Gaps()
    for gap in gaps {
        group.enter()
        client.stat(gap) { result in
            defer { group.leave() }
            switch result {
            case .success(let entry?) where entry.isDirectory:
                let item = Item(id: entry.id, path: gap, entry: entry)
                Ledger.shared.remember(item)
                healed.add(changed: [item], gone: [])
            case .success:
                // 無い、あるいはフォルダではない。その下の覚えは古い道のまま残ったもの
                absent.add(gap)
            case .failure:
                // 訊けなかった。無いとは限らないので、次の見回りでまた訊く
                break
            }
        }
    }
    group.notify(queue: .global()) {
        let found = healed.result.changed
        let settled = gone.union(absent.all)
        // 一つも答えが得られなければ、続けて訊いても同じ。次の見回りに回す
        let next = found.isEmpty && settled == gone ? 4 : round + 1
        if !found.isEmpty {
            Ledger.shared.flush()
            logger.notice("途切れた親を覚え直した: \(found.count) 件")
        }
        repairLedger(client: client, round: next, gone: settled) { more, orphans in
            completion(found + more, orphans)
        }
    }
}

/// Drive に無いと分かった道を、閉包から足し込むための箱
private final class Gaps: @unchecked Sendable {
    private let lock = NSLock()
    private var paths = Set<String>()

    func add(_ path: String) {
        lock.lock()
        paths.insert(path)
        lock.unlock()
    }

    var all: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }
}

/// 見て回った結果を閉包から足し込むための箱。錠を中に持たせて、足す場所を一か所にする
private final class Harvest: @unchecked Sendable {
    private let lock = NSLock()
    private var changed: [Item] = []
    private var gone: [NSFileProviderItemIdentifier] = []

    func add(changed newItems: [Item], gone newGone: [NSFileProviderItemIdentifier]) {
        lock.lock()
        changed.append(contentsOf: newItems)
        gone.append(contentsOf: newGone)
        lock.unlock()
    }

    var result: (changed: [Item], gone: [NSFileProviderItemIdentifier]) {
        lock.lock()
        defer { lock.unlock() }
        return (changed, gone)
    }
}

/// rclone の失敗を、File Provider が分かる誤りに直す。
///
/// 何でも `.serverUnreachable` で返すと、macOS は「繋がらない」と思って待ち続ける。
/// 合鍵切れも容量不足も直らないまま、利用者には何も伝わらない。
///
/// 見分けのつかない失敗は、決まり通り `NSCocoaErrorDomain` の
/// `NSXPCConnectionReplyInvalid` に元の誤りを添えて返す。macOS はこれを一時的な失敗として
/// 扱い、やり直す（`NSFileProviderReplicatedExtension.h` の modifyItem の項）
func providerError(for error: Error) -> Error {
    switch RcClient.classify(error) {
    case .network: return NSFileProviderError(.serverUnreachable)
    case .notFound: return NSFileProviderError(.noSuchItem)
    case .notAuthenticated: return NSFileProviderError(.notAuthenticated)
    case .quota: return NSFileProviderError(.insufficientQuota)
    case .collision: return NSFileProviderError(.filenameCollision)
    case .other:
        return NSError(
            domain: NSCocoaErrorDomain, code: NSXPCConnectionReplyInvalid,
            userInfo: [NSUnderlyingErrorKey: error])
    }
}
