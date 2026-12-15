// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import AppKit
import Combine
import Foundation

/// アップデートの設定と、起動し直すときに引き継ぐもの（UserDefaults の鍵）
enum UpdateKey {
    /// 起動したときと1日1回、自分から確かめるか（初めはオン）
    static let automatic = "update.automatic"
    static let lastChecked = "update.lastChecked"
    /// 「あとで」にした版と、そのとき
    static let remindBuild = "update.remindBuild"
    static let remindLater = "update.remindLater"
    /// 入れ替えて起動し直すところの版（起動し直したら「更新しました」を出す）
    static let installedBuild = "update.installedBuild"
}

/// 新しい版を GitHub の Release から探して、入れ替える。
///
/// - 確かめる時：起動したとき、そのあとは1日1回。メニューの「アップデートを確認…」からも確かめられる。
/// - 新しい版があれば、画面の右上に小さく知らせる。「更新して再起動」で取ってきて確かめ、入れ替えて起動し直す。
///   「あとで」にした版は、1日たつまで自分からは知らせない。
/// - 版の番号・更新先のリポジトリは、各アプリの scripts/build-app.sh が組み立てるときに Info.plist へ入れる（開発版には無い）。
/// - リポジトリは公開のものなので、GitHub のトークンは使わない。
@MainActor
public final class Updater: ObservableObject {
    public static let shared = Updater()

    public enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(ReleaseCandidate)
        case downloading(ReleaseCandidate)
        case installing(ReleaseCandidate)
        case failed(title: String, message: String)
        case updated
    }

    @Published public private(set) var phase: Phase = .idle {
        didSet {
            if phase != oldValue { AppCommon.log("知らせ：\(phase.logText)", category: "update") }
        }
    }

    @Published public private(set) var lastChecked: Date?
    /// 見つけた新しい版（「あとで」にしても覚えておく）
    @Published public private(set) var available: ReleaseCandidate?

    public let current: AppBuild?
    public let commit: String?
    /// 新しい版を探しに行く GitHub のリポジトリ（owner/name）。開発版では nil
    public let repository: String?
    private let api: URL
    private var justUpdated = false
    private var checking = false
    private var showsNextResult = false
    private var started = false
    private var timer: Timer?

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration)
    }()

    private var feed: ReleaseFeed {
        ReleaseFeed(assetName: AppCommon.identity.assetName, appBundleName: AppCommon.identity.appBundleName)
    }

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        current = (info["CFBundleVersion"] as? String).flatMap(AppBuild.init)
        commit = (info[AppCommon.commitKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
        var repository = (info[AppCommon.repositoryKey] as? String).flatMap { ReleaseFeed.isValidRepository($0) ? $0 : nil }
        var api = ReleaseFeed.defaultAPI
        #if DEBUG
        if let testAPI = AppCommonTestHooks.updateAPI {
            api = testAPI
            repository = AppCommonTestHooks.updateRepository ?? "example/app"
        }
        #endif
        self.repository = repository
        self.api = api

        let defaults = UserDefaults.standard
        defaults.register(defaults: [UpdateKey.automatic: true])
        lastChecked = defaults.object(forKey: UpdateKey.lastChecked) as? Date
        // 入れ替えて起動し直したところか（入れ替えた版で動いているときだけ、そう扱う）
        if let installed = defaults.string(forKey: UpdateKey.installedBuild) {
            if let current, AppBuild(installed) == current { justUpdated = true }
            defaults.removeObject(forKey: UpdateKey.installedBuild)
        }
    }

    // MARK: - 表示用

    /// 版の番号を、人が読める形にする（コミットの日時の形なら日時、そうでなければ番号）
    public static func label(for build: AppBuild) -> String {
        guard let date = build.date else { return "ビルド \(build.text)" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy年M月d日 H:mm"
        return formatter.string(from: date) + " の版"
    }

    public var currentLabel: String {
        let label = current.map(Self.label(for:)) ?? "開発版"
        return commit.map { "\(label)（\($0)）" } ?? label
    }

    private var isBusy: Bool {
        switch phase {
        case .downloading, .installing: true
        default: false
        }
    }

    public var canCheck: Bool { !isBusy }

    /// 起動したときと1日1回、自分から確かめるか
    public var checksAutomatically: Bool {
        get { UserDefaults.standard.bool(forKey: UpdateKey.automatic) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: UpdateKey.automatic)
        }
    }

    // MARK: - 確かめる

    /// 起動したときに1回呼ぶ
    public func start() {
        guard !started else { return }
        started = true
        AppCommon.log("動いている版：\(current?.text ?? "開発版")（\(Bundle.main.bundleURL.path)）", category: "update")
        if justUpdated {
            justUpdated = false
            phase = .updated
            UpdatePanel.shared.show(activate: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.phase == .updated else { return }
                self.close()
            }
        }
        #if DEBUG
        if let script = AppCommonTestHooks.updateScript {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.runTestScript(script) }
            return
        }
        #endif
        guard repository != nil else { return }
        // 起動したとき（落ち着いてから）
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.checkAutomatically(evenIfRecent: true)
        }
        // そのあとは1時間ごとに見て、最後に確かめてから1日たっていれば確かめる（スリープから戻ったあとも）
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkAutomatically(evenIfRecent: false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func checkAutomatically(evenIfRecent: Bool) {
        guard checksAutomatically, repository != nil, !checking, !isBusy else { return }
        if !evenIfRecent, let lastChecked, Date().timeIntervalSince(lastChecked) < 24 * 3600 - 60 { return }
        runCheck()
    }

    /// メニューの「アップデートを確認…」
    public func checkNow() {
        guard !isBusy else {
            UpdatePanel.shared.show(activate: true)
            return
        }
        guard repository != nil else {
            phase = .failed(title: "アップデートを確かめられません", message: UpdateError.noRepository.localizedDescription)
            UpdatePanel.shared.show(activate: activatesPanel)
            return
        }
        showsNextResult = true
        phase = .checking
        UpdatePanel.shared.show(activate: activatesPanel)
        if !checking { runCheck() }
    }

    private func runCheck() {
        checking = true
        Task {
            let result: Result<ReleaseCandidate?, Error>
            do {
                result = .success(try await fetchUpdate())
            } catch {
                result = .failure(error)
            }
            checking = false
            let shows = showsNextResult
            showsNextResult = false
            handle(result, shows: shows)
        }
    }

    private func handle(_ result: Result<ReleaseCandidate?, Error>, shows: Bool) {
        switch result {
        case let .success(release):
            lastChecked = Date()
            UserDefaults.standard.set(lastChecked, forKey: UpdateKey.lastChecked)
            available = release
            guard let release else {
                AppCommon.log("いまの版がいちばん新しい版です（\(current?.text ?? "開発版")）", category: "update")
                if shows { phase = .upToDate }
                return
            }
            AppCommon.log("新しい版があります：\(release.tag)", category: "update")
            guard !isBusy, shows || shouldRemind(release) else { return }
            phase = .available(release)
            UpdatePanel.shared.show(activate: shows && activatesPanel)
        case let .failure(error):
            AppCommon.log("新しい版を確かめられませんでした：\(error.localizedDescription)", category: "update")
            if shows { phase = .failed(title: "アップデートを確かめられませんでした", message: error.localizedDescription) }
        }
    }

    /// 「あとで」にした版は、1日たつまで自分からは知らせない
    private func shouldRemind(_ release: ReleaseCandidate) -> Bool {
        let defaults = UserDefaults.standard
        guard let build = defaults.string(forKey: UpdateKey.remindBuild), AppBuild(build) == release.build,
              let since = defaults.object(forKey: UpdateKey.remindLater) as? Date
        else { return true }
        return Date().timeIntervalSince(since) >= 24 * 3600 - 60
    }

    private func fetchUpdate() async throws -> ReleaseCandidate? {
        guard let repository, let url = ReleaseFeed.releasesURL(repository: repository, api: api) else {
            throw UpdateError.noRepository
        }
        let request = gitHubRequest(url, accept: "application/vnd.github+json")
        let (data, response) = try await load { try await self.session.data(for: request) }
        try Self.checkStatus(response)
        do {
            return try feed.update(inGitHubResponse: data, current: current)
        } catch {
            throw UpdateError.invalidResponse
        }
    }

    private func gitHubRequest(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let name = AppCommon.identity.settingsName
        request.setValue("\(name)-Mac/\(current?.text ?? "dev")", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// 通信の失敗を、利用者に見せる言葉に直す
    private func load<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError {
            throw UpdateError.network(error.localizedDescription)
        }
    }

    private static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return
        case 404: throw UpdateError.notFound
        case 403, 429: throw UpdateError.refused(http.statusCode)
        default: throw UpdateError.http(http.statusCode)
        }
    }

    // MARK: - 入れ替える

    /// 「更新して再起動」
    public func install() {
        guard case let .available(release) = phase else { return }
        phase = .downloading(release)
        Task {
            do {
                let zip = try await download(release)
                let folder = zip.deletingLastPathComponent()
                phase = .installing(release)
                let appURL = Bundle.main.bundleURL
                let current = self.current
                let identity = AppCommon.identity
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try UpdateInstaller.install(zip: zip, expected: release.build, current: current, appURL: appURL, identity: identity)
                    }.value
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
                try? FileManager.default.removeItem(at: folder)
                AppCommon.log("\(release.tag) に入れ替えました。起動し直します", category: "update")
                let defaults = UserDefaults.standard
                defaults.set(release.build.text, forKey: UpdateKey.installedBuild)
                defaults.removeObject(forKey: UpdateKey.remindBuild)
                defaults.removeObject(forKey: UpdateKey.remindLater)
                defaults.synchronize()
                var arguments = identity.relaunchArguments
                var inBackground = false
                #if DEBUG
                let kept = AppCommonTestHooks.keptArguments
                arguments += kept
                // 試しの自動操作で起動し直すときは、前に出さない（同じ Mac を使っている人の邪魔をしないように）
                inBackground = !kept.isEmpty
                #endif
                try UpdateInstaller.relaunch(appURL, arguments: arguments, inBackground: inBackground)
            } catch {
                AppCommon.log("新しい版に入れ替えられませんでした：\(error.localizedDescription)", category: "update")
                phase = .failed(title: "新しい版に入れ替えられませんでした", message: error.localizedDescription)
                UpdatePanel.shared.show(activate: false)
            }
        }
    }

    private func download(_ release: ReleaseCandidate) async throws -> URL {
        let request = gitHubRequest(release.assetURL, accept: "application/octet-stream")
        let (temporary, response) = try await load { try await self.session.download(for: request) }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(AppCommon.identity.settingsName)Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zip = folder.appendingPathComponent(AppCommon.identity.assetName)
        try FileManager.default.moveItem(at: temporary, to: zip)
        do {
            try Self.checkStatus(response)
            let size = (try FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)?.intValue ?? -1
            if release.assetSize > 0, size != release.assetSize { throw UpdateError.incomplete }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return zip
    }

    /// 自分から確かめたときに、知らせを前に出して操作できるようにするか（試しの自動操作のときは前に出さない）
    private var activatesPanel: Bool {
        #if DEBUG
        return AppCommonTestHooks.updateScript == nil
        #else
        return true
        #endif
    }

    // MARK: - 知らせを閉じる

    /// 「あとで」
    public func later() {
        if case let .available(release) = phase {
            UserDefaults.standard.set(release.build.text, forKey: UpdateKey.remindBuild)
            UserDefaults.standard.set(Date(), forKey: UpdateKey.remindLater)
        }
        close()
    }

    public func close() {
        if !isBusy { phase = .idle }
        UpdatePanel.shared.hide()
    }

    /// 知らせの閉じるボタンで閉じたとき
    func panelClosed() {
        if case .available = phase {
            later()
        } else if !isBusy {
            phase = .idle
        }
    }

    #if DEBUG
    /// -testUpdateScript：起動したら確かめ、install を含めば新しい版に入れ替えるところまで進める
    private func runTestScript(_ script: String) {
        checkNow()
        guard script.contains("install") else { return }
        var observer: AnyCancellable?
        observer = $phase.sink { [weak self] phase in
            guard case .available = phase else { return }
            observer?.cancel()
            DispatchQueue.main.async { self?.install() }
        }
        testObserver = observer
    }

    private var testObserver: AnyCancellable?
    #endif
}

extension Updater.Phase {
    var logText: String {
        switch self {
        case .idle: "なし"
        case .checking: "確かめている"
        case .upToDate: "いちばん新しい版"
        case let .available(release): "新しい版がある（\(release.tag)）"
        case let .downloading(release): "取ってきている（\(release.tag)）"
        case let .installing(release): "入れ替えている（\(release.tag)）"
        case let .failed(title, message): "\(title)：\(message)"
        case .updated: "更新した"
        }
    }
}

enum UpdateError: LocalizedError {
    case noRepository
    case notFound
    case refused(Int)
    case http(Int)
    case network(String)
    case invalidResponse
    case incomplete

    var errorDescription: String? {
        switch self {
        case .noRepository:
            "このアプリには、新しい版を探しに行く先が入っていません（開発版など）。scripts/build-app.sh で組み立てたアプリで使えます。"
        case .notFound:
            "GitHub にリポジトリが見つかりません。リポジトリが非公開になっていないか確かめてください。"
        case let .refused(code):
            "GitHub に断られました（\(code)）。しばらくしてから、もう一度お試しください。"
        case let .http(code):
            "GitHub から思わぬ返事がありました（\(code)）。"
        case let .network(message):
            "GitHub に接続できませんでした（\(message)）。"
        case .invalidResponse:
            "GitHub の返事を読めませんでした。"
        case .incomplete:
            "新しい版の zip を最後まで取れませんでした。もう一度お試しください。"
        }
    }
}
