// AppCommon：自作の Mac アプリで共通に使う部品（GitHub の Release からの更新と、iCloud Drive での設定の同期）。
// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import Foundation
import os

/// アプリごとの名前。起動したときに AppCommon.configure で1回だけ渡す
public struct AppIdentity: Sendable {
    /// 人に見せる名前（例：InputHub、まっくら）
    public let displayName: String
    /// Release の zip に入れるアプリの名前（例：InputHub.app）
    public let appBundleName: String
    /// Release に付ける zip の名前（例：InputHub.zip）
    public let assetName: String
    /// 前の版や設定のバックアップを置く、~/Library/Application Support の中のフォルダーの名前
    public let supportFolderName: String
    /// iCloud Drive の同期フォルダーに置く設定のファイルの名前（拡張子なし）。書き出したファイルにも印として入れる
    public let settingsName: String
    /// 更新して起動し直すときに、アプリへ渡す引数（例：ウインドウを開かずに起動する --no-window）
    public let relaunchArguments: [String]

    public init(
        displayName: String, appBundleName: String, assetName: String, supportFolderName: String, settingsName: String,
        relaunchArguments: [String] = []
    ) {
        self.displayName = displayName
        self.appBundleName = appBundleName
        self.assetName = assetName
        self.supportFolderName = supportFolderName
        self.settingsName = settingsName
        self.relaunchArguments = relaunchArguments
    }

    /// configure を呼ぶ前に使う仮の名前（アプリの Info.plist から作る）
    static var fallback: AppIdentity {
        let name = (Bundle.main.infoDictionary?["CFBundleName"] as? String) ?? ProcessInfo.processInfo.processName
        let file = name.replacingOccurrences(of: " ", with: "")
        return AppIdentity(
            displayName: name, appBundleName: Bundle.main.bundleURL.lastPathComponent, assetName: "\(file).zip",
            supportFolderName: name, settingsName: file
        )
    }
}

public enum AppCommon {
    /// 組み立てるときに scripts が Info.plist に入れる鍵（開発版には無い）
    public static let repositoryKey = "AppUpdateRepository"
    public static let commitKey = "AppGitCommit"

    nonisolated(unsafe) public private(set) static var identity = AppIdentity.fallback
    nonisolated(unsafe) private static var appLog: ((String) -> Void)?

    /// 起動したときに1回呼ぶ。log を渡すと、更新と同期の記録をアプリの記録にも書く
    public static func configure(_ identity: AppIdentity, log: ((String) -> Void)? = nil) {
        self.identity = identity
        appLog = log
    }

    /// 前の版や設定のバックアップを置くフォルダー（~/Library/Application Support/<アプリ>）
    static var supportFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(identity.supportFolderName, isDirectory: true)
    }

    private static let loggers = OSAllocatedUnfairLock(initialState: [String: Logger]())

    /// 記録を残す（システムのログと、アプリの記録）
    static func log(_ message: String, category: String) {
        let logger = loggers.withLock { cache -> Logger in
            if let logger = cache[category] { return logger }
            let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "AppCommon", category: category)
            cache[category] = logger
            return logger
        }
        logger.notice("\(message, privacy: .public)")
        appLog?(message)
        #if DEBUG
        AppCommonTestHooks.log("\(category): \(message)")
        #endif
    }
}

#if DEBUG
/// 開発版（swift build のデバッグ版）だけで使える、試しのための引数。
///   -testUpdateAPI <URL> -testUpdateRepository <owner/name>  更新を探しに行く先を、試しのサーバーに替える
///   -testUpdateScript check|install                          起動したら確かめる（install なら入れ替えまで進める）
///   -testSyncFolder <フォルダー>                             iCloud Drive の代わりに使うフォルダー
///   -testSyncChoice useRemote|useLocal|off                   はじめて同期するときの問いに、この答えを返す
///   -testSyncPoll <秒>                                       iCloud のファイルを見に行く間隔（ふだんは 60 秒）
///   -testLog <ファイル>                                      記録をこのファイルにも書く
enum AppCommonTestHooks {
    static func value(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-" + name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static var updateAPI: URL? { value("testUpdateAPI").flatMap(URL.init(string:)) }
    static var updateRepository: String? { value("testUpdateRepository") }
    static var updateScript: String? { value("testUpdateScript") }
    static var syncFolder: URL? { value("testSyncFolder").map { URL(fileURLWithPath: $0, isDirectory: true) } }
    static var syncChoice: String? { value("testSyncChoice") }
    static var syncPoll: TimeInterval? { value("testSyncPoll").flatMap(TimeInterval.init) }

    /// 起動し直すときに引き継ぐ引数
    static var keptArguments: [String] {
        let kept: Set<String> = [
            "-testUpdateAPI", "-testUpdateRepository", "-testSyncFolder", "-testSyncChoice", "-testSyncPoll", "-testLog",
        ]
        var result: [String] = []
        var iterator = ProcessInfo.processInfo.arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            guard kept.contains(argument), let value = iterator.next() else { continue }
            result += [argument, value]
        }
        return result
    }

    private static let logLock = NSLock()

    static func log(_ message: String) {
        guard let path = value("testLog") else { return }
        logLock.lock()
        defer { logLock.unlock() }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "\(formatter.string(from: Date())) [\(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: path))
        }
    }
}
#endif
