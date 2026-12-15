// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import AppKit
import Foundation
import SystemConfiguration
import UniformTypeIdentifiers

/// 設定を、iCloud Drive の「Mac アプリの設定」フォルダーに置いたファイル（アプリごとに1つ）で、ほかの Mac と同じにする。
///
/// - アプリは、ほかの Mac でも使える設定だけを JSON にして渡し（snapshot）、受け取った設定を入れる（apply）。
///   この Mac だけの設定（ログイン時に開く・その Mac のモニターの値など）は渡さない。
/// - 設定を変えたら localDidChange() を呼ぶ。少し待ってから iCloud に書く。
/// - ほかの Mac が書いたら（ファイルの変化の知らせと、60 秒ごとの見回りで気づく）、この Mac に入れる。
/// - 両方の Mac で変えたときは、あとで変えたほうを使う。
/// - この Mac で初めて同期するとき、iCloud に違う設定があれば、どちらを使うかを聞く
///   （この Mac の設定がまだ初めの状態なら聞かずに iCloud の設定を使う）。
/// - この Mac の設定を上書きする前には、~/Library/Application Support/<アプリ>/設定のバックアップ/ に残す（10 個まで）。
/// - 新しい版のアプリが保存した設定（settingsVersion がこの版より大きい）と、入れられなかった設定（apply が失敗した）は、
///   iCloud の設定が変わるまで、この Mac の設定で上書きしない（古い版のアプリが、新しい版の設定を消さないように）。
///   アプリは、古い版では読み落とす形に設定を変えたら settingsVersion を上げる。apply で、この版では読めない設定だと
///   分かったときは NewerSettingsError を投げる。
@MainActor
public final class SettingsSync: ObservableObject {
    public enum State: Equatable {
        case off
        case unavailable(String)
        case synced(Date)
        /// iCloud にまだ設定が無く、この Mac の設定も初めのまま（書かずに待っている）
        case waiting(Date)
        case failed(String)
    }

    /// アプリが作った SettingsSync（メニューから使う）
    public private(set) static var shared: SettingsSync?
    /// iCloud Drive の中の、設定を置くフォルダーの名前
    nonisolated public static let folderName = "Mac アプリの設定"

    @Published public private(set) var state: State = .off
    @Published public private(set) var isEnabled: Bool

    private let identity: AppIdentity
    private let settingsVersion: Int
    private let snapshot: () -> Data?
    private let apply: (Data) throws -> Void
    private let isPristine: () -> Bool
    private let defaults = UserDefaults.standard
    private var presenter: SyncFilePresenter?
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var pendingWork: DispatchWorkItem?
    private var running = false
    private var runAgain = false
    private var started = false
    private var lastStamp: FileStamp?
    /// 入れられなかった iCloud の設定と、そのわけ（この設定のままのあいだは、上書きしない）
    private var refused: (remote: SyncDocument, message: String)?

    private enum Key {
        /// iCloud Drive で同期するか（初めはオン。この Mac だけの設定）
        static let enabled = "sync.enabled"
        /// この Mac が最後に iCloud と合わせたときの設定
        static let base = "sync.base"
        /// 合わせたあとに、この Mac で最後に設定を変えた時刻
        static let localChangedAt = "sync.localChangedAt"
    }

    /// - Parameters:
    ///   - settingsVersion: アプリの設定の形の版（初めは 1。古い版のアプリが読み落とす形に変えたら上げる）
    ///   - snapshot: ほかの Mac でも使える設定を、JSON のオブジェクトにしたもの（読めないときは nil）
    ///   - apply: iCloud や読み込んだファイルの設定（snapshot と同じ形の JSON）を、この Mac に入れる
    ///   - isPristine: この Mac の設定が、まだ何も変えていない初めの状態か（初めて同期するとき、聞かずに iCloud の設定を使う）
    public init(
        settingsVersion: Int = 1, snapshot: @escaping () -> Data?, apply: @escaping (Data) throws -> Void,
        isPristine: @escaping () -> Bool = { false }
    ) {
        identity = AppCommon.identity
        self.settingsVersion = settingsVersion
        self.snapshot = snapshot
        self.apply = apply
        self.isPristine = isPristine
        defaults.register(defaults: [Key.enabled: true])
        isEnabled = defaults.bool(forKey: Key.enabled)
        Self.shared = self
    }

    // MARK: - 置き場所

    nonisolated static var iCloudDriveRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    nonisolated static var folderURL: URL {
        #if DEBUG
        if let folder = AppCommonTestHooks.syncFolder { return folder }
        #endif
        return iCloudDriveRoot.appendingPathComponent(folderName, isDirectory: true)
    }

    /// この アプリの設定のファイル（iCloud Drive › Mac アプリの設定 › <アプリ>.json）
    public var fileURL: URL { Self.folderURL.appendingPathComponent("\(identity.settingsName).json") }

    private var unavailableReason: String? {
        #if DEBUG
        if AppCommonTestHooks.syncFolder != nil { return nil }
        #endif
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: Self.iCloudDriveRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "この Mac では iCloud Drive が使えません。システム設定の「Apple アカウント › iCloud」で iCloud Drive をオンにしてください。"
        }
        return nil
    }

    private var pollInterval: TimeInterval {
        #if DEBUG
        if let seconds = AppCommonTestHooks.syncPoll { return max(seconds, 0.5) }
        #endif
        return 60
    }

    // MARK: - 始める・止める

    /// 起動したときに1回呼ぶ（アプリの設定を読み込んだあと）
    public func start() {
        guard !started else { return }
        started = true
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule("スリープから戻った", after: 5) }
        }
        if isEnabled {
            begin()
        } else {
            state = .off
        }
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Key.enabled)
        if enabled {
            log("iCloud Drive での同期をオンにしました")
            // 入れられなかった設定も、もう一度確かめる（初めてのときと同じに、違えばどちらを使うかを聞く）
            refused = nil
            if started { begin() }
        } else {
            log("iCloud Drive での同期をオフにしました")
            end()
            // もう一度オンにしたときは、初めてのときと同じに扱う（違えば、どちらの設定を使うかを聞く）
            defaults.removeObject(forKey: Key.base)
            defaults.removeObject(forKey: Key.localChangedAt)
            state = .off
        }
    }

    private func begin() {
        if let reason = unavailableReason {
            state = .unavailable(reason)
            log(reason)
            return
        }
        let presenter = SyncFilePresenter(url: fileURL) { [weak self] in
            Task { @MainActor in self?.schedule("iCloud の設定が変わった（知らせ）", after: 0.5) }
        }
        NSFileCoordinator.addFilePresenter(presenter)
        self.presenter = presenter
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        log("iCloud Drive で同期します：\(Self.folderName)/\(identity.settingsName).json")
        schedule("起動", after: 0)
    }

    private func end() {
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
        timer?.invalidate()
        timer = nil
        pendingWork?.cancel()
        pendingWork = nil
    }

    // MARK: - 気づく

    /// この Mac で設定を変えたら呼ぶ（少し待ってから iCloud に書く）
    public func localDidChange() {
        guard isEnabled, started else { return }
        if let raw = snapshot(), let local = try? SyncDocument.canonical(raw), local != defaults.data(forKey: Key.base) {
            defaults.set(Date(), forKey: Key.localChangedAt)
        }
        schedule("この Mac で設定を変えた", after: 1.5)
    }

    /// いますぐ iCloud と合わせる
    public func syncNow() {
        schedule("いま同期する", after: 0)
    }

    private func poll() {
        if FileStamp(url: fileURL) != lastStamp {
            schedule("iCloud の設定が変わった（見回り）", after: 0)
        }
    }

    private func schedule(_ reason: String, after delay: TimeInterval) {
        guard isEnabled, presenter != nil else { return }
        pendingWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.reconcile(reason) }
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - 合わせる

    private func reconcile(_ reason: String) {
        guard isEnabled, presenter != nil else { return }
        if running {
            runAgain = true
            return
        }
        running = true
        Task { @MainActor in
            await self.performReconcile(reason)
            self.running = false
            if self.runAgain {
                self.runAgain = false
                self.schedule("続き", after: 0.2)
            }
        }
    }

    private func performReconcile(_ reason: String) async {
        guard let raw = snapshot(), let local = try? SyncDocument.canonical(raw) else {
            state = .failed("この Mac の\(identity.displayName)の設定を読めませんでした。")
            return
        }
        let fileURL = self.fileURL
        let presenter = self.presenter
        let read = await Task.detached { Self.read(fileURL, presenter: presenter) }.value
        var remote: SyncDocument?
        switch read {
        case let .success(document):
            remote = document
        case let .failure(error):
            if case let SyncDocument.ReadError.newerFormat(format) = error {
                fail("iCloud の設定は、新しい版の\(identity.displayName)が保存したもの（形 \(format)）です。この Mac の\(identity.displayName)を更新してください。")
                lastStamp = FileStamp(url: fileURL)
                return
            }
            guard case SyncDocument.ReadError.unreadable = error else {
                fail(describe(error))
                return
            }
            // 壊れたファイルは脇へよけて（消さずに残す）、この Mac の設定を書き直す
            let aside = await Task.detached { Self.setAside(fileURL, presenter: presenter) }.value
            log("iCloud の設定のファイルを読めないため、よけました：\(aside?.lastPathComponent ?? "（よけられませんでした）")")
            if aside == nil {
                fail("iCloud の設定のファイル（\(fileURL.lastPathComponent)）を読めません。")
                return
            }
        }
        if let remote, remote.app != identity.settingsName {
            fail("iCloud の \(fileURL.lastPathComponent) は、\(identity.displayName)の設定ではありません（\(remote.app)）。")
            return
        }
        guard isEnabled else { return }
        // 新しい版のアプリが保存した設定や、入れられなかった設定は、変わるまで読まず、上書きもしない
        if let remote, remote.settingsVersion > settingsVersion {
            fail(newerMessage + "（設定の形 \(remote.settingsVersion)）")
            lastStamp = FileStamp(url: fileURL)
            return
        }
        if let refused {
            if let remote, remote == refused.remote {
                fail(refused.message)
                lastStamp = FileStamp(url: fileURL)
                return
            }
            self.refused = nil
        }

        let base = defaults.data(forKey: Key.base)
        let action = SyncPlanner.decide(
            local: local, remote: remote?.settings, base: base, remoteSavedAt: remote?.savedAt,
            localChangedAt: defaults.object(forKey: Key.localChangedAt) as? Date, localIsPristine: isPristine()
        )
        if (action != .none && action != .wait) || reason == "起動" || reason == "いま同期する" {
            log("確かめました（\(reason)）：\(action.logText)")
        }
        switch action {
        case .none:
            markSynced(local)
        case .wait:
            // 合わせた設定（base）は変えない。ほかの Mac の設定が届けば、初めのままなので聞かずに入れる
            state = .waiting(Date())
        case .upload:
            await upload(local)
        case .download:
            // 合わせたあとに変えた設定や、初めの状態でない設定を上書きするときは、バックアップを残す
            if let remote { download(remote, local: local, keepsBackup: base.map { local != $0 } ?? !isPristine()) }
        case .askFirstTime:
            guard let remote else { break }
            switch askFirstTime(remote) {
            case .useRemote:
                download(remote, local: local, keepsBackup: true)
            case .useLocal:
                await upload(local)
            case .stop:
                setEnabled(false)
            }
        }
        lastStamp = FileStamp(url: fileURL)
    }

    private func upload(_ local: Data) async {
        let savedAt = (defaults.object(forKey: Key.localChangedAt) as? Date) ?? Date()
        let document = SyncDocument(
            app: identity.settingsName, savedAt: savedAt, savedBy: Self.computerName, settings: local, settingsVersion: settingsVersion
        )
        let fileURL = self.fileURL
        let presenter = self.presenter
        let result = await Task.detached { Result { try Self.write(document, to: fileURL, presenter: presenter) } }.value
        switch result {
        case .success:
            markSynced(local)
            log("この Mac の設定を iCloud に書きました")
        case let .failure(error):
            fail(describe(error))
        }
    }

    private func download(_ remote: SyncDocument, local: Data, keepsBackup: Bool) {
        if keepsBackup { backUp(local, note: "iCloud の設定を入れる前") }
        do {
            try apply(remote.settings)
        } catch {
            let message = error is NewerSettingsError
                ? newerMessage
                : "iCloud の設定を入れられませんでした（\(error.localizedDescription)）。iCloud の設定が変わるまでは、上書きしません。"
                    + "この Mac の設定に合わせるときは、同期をいったん外して付け直し、「この Mac の設定を使う」を選んでください。"
            refused = (remote, message)
            fail(message)
            return
        }
        refused = nil
        // 入れた設定を「合わせた設定」として覚える（アプリが入れるときに形を直したなら、直した形が次に iCloud へ書かれる）
        markSynced(remote.settings)
        log("\(remote.savedBy.isEmpty ? "ほかの Mac" : remote.savedBy) の設定（\(Self.format(remote.savedAt)) に保存）を入れました")
    }

    private func markSynced(_ settings: Data) {
        defaults.set(settings, forKey: Key.base)
        defaults.removeObject(forKey: Key.localChangedAt)
        state = .synced(Date())
    }

    private var newerMessage: String {
        let name = identity.displayName
        return "iCloud の設定は、新しい版の\(name)が保存したものです。この Mac の\(name)を更新してください（それまでは、iCloud の設定を読まず、上書きもしません）"
    }

    private func fail(_ message: String) {
        if state != .failed(message) { log(message) }
        state = .failed(message)
    }

    // MARK: - 初めて同期するとき

    private enum FirstTimeChoice {
        case useRemote, useLocal, stop
    }

    private func askFirstTime(_ remote: SyncDocument) -> FirstTimeChoice {
        #if DEBUG
        switch AppCommonTestHooks.syncChoice {
        case "useRemote": return .useRemote
        case "useLocal": return .useLocal
        case "off": return .stop
        default:
            // 試しているときは、問いを画面に出さない（選ばなかったものとして同期を止める）
            if AppCommonTestHooks.syncFolder != nil {
                log("どちらの設定を使うかの問い（試しのため出さない）：同期を止めます")
                return .stop
            }
        }
        #endif
        let name = identity.displayName
        let alert = NSAlert()
        alert.messageText = "iCloud Drive に、ほかの Mac の\(name)の設定があります"
        alert.informativeText = """
            \(remote.savedBy.isEmpty ? "ほかの Mac" : remote.savedBy) で \(Self.format(remote.savedAt)) に保存した設定で、この Mac の設定と違います。どちらに合わせますか？

            「iCloud の設定を使う」を選ぶと、この Mac のいまの設定はバックアップとして残します（「設定の同期 › 設定を読み込む…」で戻せます）。
            """
        alert.addButton(withTitle: "iCloud の設定を使う")
        alert.addButton(withTitle: "この Mac の設定を使う")
        alert.addButton(withTitle: "同期しない")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .useRemote
        case .alertSecondButtonReturn: return .useLocal
        default: return .stop
        }
    }

    // MARK: - 書き出す・読み込む

    /// 「設定を書き出す…」：ほかの Mac でも使える設定を JSON のファイルにする
    public func exportSettings() {
        guard let raw = snapshot(), (try? SyncDocument.canonical(raw)) != nil else {
            showAlert("設定を書き出せませんでした", "この Mac の\(identity.displayName)の設定を読めませんでした。")
            return
        }
        let panel = NSSavePanel()
        panel.title = "\(identity.displayName)の設定を書き出す"
        panel.message = "ほかの Mac でも使える設定だけを書き出します。ほかの Mac では「設定を読み込む…」で読み込めます。"
        panel.nameFieldStringValue = "\(identity.displayName)の設定.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try exportSettings(to: url)
        } catch {
            showAlert("設定を書き出せませんでした", error.localizedDescription)
        }
    }

    /// ほかの Mac でも使える設定を、url に書き出す
    public func exportSettings(to url: URL) throws {
        guard let raw = snapshot() else { throw SyncDocument.ReadError.unreadable }
        let settings = try SyncDocument.canonical(raw)
        let document = SyncDocument(
            app: identity.settingsName, savedAt: Date(), savedBy: Self.computerName, settings: settings, settingsVersion: settingsVersion
        )
        try document.encoded().write(to: url, options: .atomic)
        log("設定を書き出しました：\(url.lastPathComponent)")
    }

    /// 「設定を読み込む…」：書き出したファイル（またはバックアップ）の設定に置き換える
    public func importSettings() {
        let panel = NSOpenPanel()
        panel.title = "\(identity.displayName)の設定を読み込む"
        panel.message = "「設定を書き出す…」で書き出したファイルか、設定のバックアップを選んでください。"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importSettings(from: url, confirm: true)
    }

    /// url の設定に置き換える（confirm なら、置き換える前に聞く）
    public func importSettings(from url: URL, confirm: Bool) {
        let name = identity.displayName
        let document: SyncDocument
        do {
            document = try SyncDocument.decode(Data(contentsOf: url))
        } catch SyncDocument.ReadError.newerFormat {
            showAlert("設定を読み込めませんでした", "新しい版の\(name)で書き出した設定です。この Mac の\(name)を更新してから読み込んでください。")
            return
        } catch {
            showAlert("設定を読み込めませんでした", "\(url.lastPathComponent) は、書き出した設定のファイルではありません。")
            return
        }
        guard document.app == identity.settingsName else {
            showAlert("\(name)の設定ではありません", "\(url.lastPathComponent) は「\(document.app)」の設定です。")
            return
        }
        guard document.settingsVersion <= settingsVersion else {
            showAlert("設定を読み込めませんでした", "新しい版の\(name)で書き出した設定です。この Mac の\(name)を更新してから読み込んでください。")
            return
        }
        if confirm {
            let alert = NSAlert()
            alert.messageText = "読み込んだ設定に置き換えますか？"
            let from = document.savedBy.isEmpty ? "" : "\(document.savedBy) で "
            alert.informativeText = "\(from)\(Self.format(document.savedAt)) に保存した\(name)の設定です。この Mac のいまの設定は、バックアップとして残します。"
                + (isEnabled ? "iCloud Drive で同期しているほかの Mac にも伝わります。" : "")
            alert.addButton(withTitle: "置き換える")
            alert.addButton(withTitle: "やめる")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        if let raw = snapshot(), let local = try? SyncDocument.canonical(raw) {
            backUp(local, note: "読み込む前")
        }
        do {
            try apply(document.settings)
            log("設定を読み込みました：\(url.lastPathComponent)")
        } catch {
            showAlert("設定を読み込めませんでした", error.localizedDescription)
            return
        }
        localDidChange()
    }

    // MARK: - 状態を見せる

    /// メニューに出す短い状態
    public var menuStatusText: String {
        switch state {
        case .off: "同期はオフです"
        case .unavailable: "iCloud Drive が使えません"
        case let .synced(date): "同期しています（\(Self.format(date)) に確かめました）"
        case .waiting: "iCloud にまだ設定がありません"
        case .failed: "同期できていません（詳しくはここを選ぶ）"
        }
    }

    /// 詳しい状態
    public var statusText: String {
        switch state {
        case .off: "iCloud Drive での同期はオフです。"
        case let .unavailable(reason): reason
        case let .synced(date): "iCloud Drive と同じ設定です（\(Self.format(date)) に確かめました）。"
        case let .waiting(date):
            "iCloud Drive には、まだ\(identity.displayName)の設定がありません（\(Self.format(date)) に確かめました）。"
                + "ほかの Mac の設定が届けば取り込み、この Mac で設定を変えれば iCloud に書き出します。"
        case let .failed(message): message
        }
    }

    /// 「同期の状態」：詳しい状態と、設定のファイルの場所を見せる
    public func showStatus() {
        let alert = NSAlert()
        alert.messageText = "\(identity.displayName)の設定の同期"
        alert.informativeText = """
            \(statusText)

            設定のファイル：iCloud Drive › \(Self.folderName) › \(fileURL.lastPathComponent)
            ほかの Mac でも使える設定だけを同期します。この Mac だけの設定（ログイン時に開くなど）は同期しません。
            """
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Finder で表示")
        if isEnabled { alert.addButton(withTitle: "いま同期する") }
        NSApp.activate()
        switch alert.runModal() {
        case .alertSecondButtonReturn:
            let url = FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : Self.folderURL
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .alertThirdButtonReturn:
            syncNow()
        default:
            break
        }
    }

    // MARK: - 下まわり

    private func backUp(_ settings: Data, note: String) {
        let folder = AppCommon.supportFolder.appendingPathComponent("設定のバックアップ", isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = folder.appendingPathComponent("\(identity.settingsName)-\(formatter.string(from: Date())).json")
        let document = SyncDocument(app: identity.settingsName, savedAt: Date(), savedBy: Self.computerName, settings: settings)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try document.encoded().write(to: url, options: .atomic)
            log("この Mac の設定をバックアップしました（\(note)）：\(url.lastPathComponent)")
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let backups = files.filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix(identity.settingsName + "-") }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            for old in backups.dropFirst(10) { try? FileManager.default.removeItem(at: old) }
        } catch {
            log("バックアップできませんでした：\(error.localizedDescription)")
        }
    }

    private func describe(_ error: Error) -> String {
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        let denied = [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(nsError.code) && nsError.domain == NSCocoaErrorDomain
            || [nsError, underlying].contains { $0?.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains($0?.code ?? 0) }
        if denied {
            return "iCloud Drive の「\(Self.folderName)」を読み書きできません。システム設定の「プライバシーとセキュリティ › ファイルとフォルダ」で、\(identity.displayName)の「iCloud Drive」をオンにしてください。"
        }
        return "iCloud Drive の設定のファイルを読み書きできませんでした（\(error.localizedDescription)）。"
    }

    private func showAlert(_ title: String, _ message: String) {
        #if DEBUG
        // 試しているとき（-testSyncFolder）は、画面に出さずに記録に残す
        if AppCommonTestHooks.syncFolder != nil {
            log("知らせ（試しのため出さない）：\(title)／\(message)")
            return
        }
        #endif
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }

    private func log(_ message: String) {
        AppCommon.log(message, category: "sync")
    }

    /// この Mac の名前（システム設定の「共有」の名前）
    nonisolated static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "この Mac"
    }

    nonisolated static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "H:mm" : "M月d日 H:mm"
        return formatter.string(from: date)
    }

    // MARK: - ファイル（別のスレッドで動く）

    nonisolated private static func read(_ url: URL, presenter: NSFilePresenter?) -> Result<SyncDocument?, Error> {
        var coordinationError: NSError?
        var result: Result<SyncDocument?, Error> = .success(nil)
        NSFileCoordinator(filePresenter: presenter).coordinate(readingItemAt: url, options: [], error: &coordinationError) { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                result = .success(try SyncDocument.decode(Data(contentsOf: url)))
            } catch {
                result = .failure(error)
            }
        }
        if let coordinationError { return .failure(coordinationError) }
        return result
    }

    nonisolated private static func write(_ document: SyncDocument, to url: URL, presenter: NSFilePresenter?) throws {
        let data = try document.encoded()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { url in
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        // iCloud が残した食い違い（ほかの Mac と同時に書いたとき）は、いま書いたものを正しいものとする
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            version.isResolved = true
        }
    }

    /// 読めないファイルを、同じフォルダーの別の名前へよける
    nonisolated private static func setAside(_ url: URL, presenter: NSFilePresenter?) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = url.deletingPathExtension().lastPathComponent
        let aside = url.deletingLastPathComponent().appendingPathComponent("\(name)（読めなかったもの \(formatter.string(from: Date()))）.json")
        var coordinationError: NSError?
        var moved = false
        NSFileCoordinator(filePresenter: presenter).coordinate(
            writingItemAt: url, options: .forMoving, writingItemAt: aside, options: .forReplacing, error: &coordinationError
        ) { from, to in
            moved = (try? FileManager.default.moveItem(at: from, to: to)) != nil
        }
        return moved && coordinationError == nil ? aside : nil
    }
}

private extension SyncPlanner.Action {
    var logText: String {
        switch self {
        case .none: "同じ"
        case .upload: "この Mac の設定を iCloud に書く"
        case .download: "iCloud の設定をこの Mac に入れる"
        case .askFirstTime: "初めての同期で、両方に違う設定がある"
        case .wait: "iCloud にまだ設定が無い（この Mac は初めの設定のままなので、書かずに待つ）"
        }
    }
}

/// iCloud の設定のファイルが変わったことを知らせてもらう
private final class SyncFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let onChange: @Sendable () -> Void

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        presentedItemURL = url
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        presentedItemOperationQueue = queue
        self.onChange = onChange
    }

    func presentedItemDidChange() { onChange() }
    func presentedItemDidGain(_ version: NSFileVersion) { onChange() }
    func presentedItemDidResolveConflict(_ version: NSFileVersion) { onChange() }

    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        onChange()
        completionHandler(nil)
    }
}

/// ファイルが変わったかを見分けるための、更新日時・大きさ・番号
private struct FileStamp: Equatable {
    let modified: Date?
    let size: Int?
    let number: Int?

    init?(url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        modified = attributes[.modificationDate] as? Date
        size = (attributes[.size] as? NSNumber)?.intValue
        number = (attributes[.systemFileNumber] as? NSNumber)?.intValue
    }
}

/// apply の中で、受け取った設定が新しい版のアプリのもので、この版では読み落としがあると分かったときに投げる。
/// iCloud の設定は、変わるまで上書きしない（この Mac のアプリを更新すれば、入れられる）。
public struct NewerSettingsError: LocalizedError {
    public init() {}
    public var errorDescription: String? { "新しい版のアプリが保存した設定で、この版では読めません。アプリを更新してください。" }
}
