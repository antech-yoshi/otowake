// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import AppKit
import Foundation
import Security

/// 取ってきた zip（新しい版）を確かめて、いま動いているアプリと入れ替える。
///
/// 入れ替える前に、次の順で確かめる（どこかで止まったら、動いているアプリには触れない）。
///   1. zip の中がアプリ（例：InputHub.app）だけで、展開先の外へ書き出すパスが無い
///   2. アプリの種類（バンドル ID）がこのアプリと同じで、版の番号が Release の版と同じ・いまの版より新しい
///   3. 署名が、いま動いているアプリの署名の要件（同じ開発用証明書・同じバンドル ID）を満たす。
///      同じなら、アクセシビリティなどの許可も、そのまま使える
/// 入れ替えは、同じボリュームに展開したアプリと名前を入れ替える1回の操作で行い、前の版は zip にして1つだけ残す。
enum UpdateInstaller {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 前の版を zip で1つだけ残す場所（~/Library/Application Support/<アプリ>/<アプリ>-previous.zip）
    static func backupURL(for identity: AppIdentity) -> URL {
        let base = (identity.assetName as NSString).deletingPathExtension
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(identity.supportFolderName, isDirectory: true)
            .appendingPathComponent("\(base)-previous.zip")
    }

    /// zip を確かめてから、appURL のアプリと入れ替える
    static func install(zip: URL, expected: AppBuild, current: AppBuild?, appURL: URL, identity: AppIdentity) throws {
        let fileManager = FileManager.default
        let feed = ReleaseFeed(assetName: identity.assetName, appBundleName: identity.appBundleName)

        let listing = try run("/usr/bin/zipinfo", ["-1", zip.path])
        let entries = listing.split(separator: "\n").map(String.init)
        guard !entries.isEmpty, entries.allSatisfy(feed.isAcceptableArchiveEntry) else {
            throw Failure(message: "取ってきた zip の中身が、\(identity.displayName)のアプリだけではありません。")
        }

        // アプリと同じボリュームの一時フォルダーに展開する（入れ替えを名前の付け替え1回で済ませるため）
        let work = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: appURL, create: true)
        defer { try? fileManager.removeItem(at: work) }
        try run("/usr/bin/ditto", ["-x", "-k", "--noqtn", zip.path, work.path])
        let newApp = work.appendingPathComponent(identity.appBundleName, isDirectory: true)

        guard let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String, bundleID == Bundle.main.bundleIdentifier else {
            throw Failure(message: "取ってきたアプリが、\(identity.displayName)ではありません。")
        }
        guard let build = (info["CFBundleVersion"] as? String).flatMap(AppBuild.init), build == expected else {
            throw Failure(message: "取ってきたアプリの版の番号が、Release の版（\(expected)）と合いません。")
        }
        if let current, build <= current {
            throw Failure(message: "取ってきたアプリは、いまの版より新しくありません。")
        }
        try checkSignature(of: newApp)

        try swap(newApp, into: appURL)
        // 入れ替えたので、newApp の場所には前の版が入っている
        backUp(previousApp: newApp, to: backupURL(for: identity))
    }

    /// app の署名が、いま動いているアプリの署名の要件（designated requirement）を満たすか
    static func checkSignature(of app: URL) throws {
        var selfCode: SecCode?
        var selfStatic: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess, let selfStatic,
              SecCodeCopyDesignatedRequirement(selfStatic, [], &requirement) == errSecSuccess, let requirement
        else {
            throw Failure(message: "いま動いているアプリの署名を読めないため、入れ替えません。")
        }
        var newStatic: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &newStatic) == errSecSuccess, let newStatic else {
            throw Failure(message: "取ってきたアプリの署名を読めません。")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let status = SecStaticCodeCheckValidityWithErrors(newStatic, flags, requirement, nil)
        guard status == errSecSuccess else {
            throw Failure(message: "取ってきたアプリの署名が、いまのアプリと違うため入れ替えません（\(status)）。")
        }
    }

    /// newApp を appURL に置く（appURL にあったアプリは newApp の場所へ移る）
    private static func swap(_ newApp: URL, into appURL: URL) throws {
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            try FileManager.default.moveItem(at: newApp, to: appURL)
            return
        }
        let result = newApp.withUnsafeFileSystemRepresentation { from in
            appURL.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { return Int32(-1) }
                return renamex_np(from, to, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else {
            let code = errno
            if code == EACCES || code == EPERM {
                throw Failure(message: "アプリを入れ替える権限がありません（\(appURL.path)）。")
            }
            throw Failure(message: "アプリを入れ替えられませんでした（\(String(cString: strerror(code)))）。")
        }
    }

    /// 前の版を zip にして残す（前に残したものは置き換える）。残せなくても入れ替えは続ける
    private static func backUp(previousApp: URL, to backupURL: URL) {
        guard FileManager.default.fileExists(atPath: previousApp.path) else { return }
        let folder = backupURL.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".previous-\(UUID().uuidString).zip")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", previousApp.path, temporary.path])
            try? FileManager.default.removeItem(at: backupURL)
            try FileManager.default.moveItem(at: temporary, to: backupURL)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    /// このアプリが終わるのを待ってから appURL を開く小さな手順を走らせ、このアプリを終える
    @MainActor static func relaunch(_ appURL: URL, arguments: [String] = [], inBackground: Bool = false) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = #"i=0; while /bin/kill -0 "$1" 2>/dev/null && [ "$i" -lt 150 ]; do /bin/sleep 0.2; i=$((i+1)); done; shift; exec /usr/bin/open "$@""#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", String(pid)] + (inBackground ? ["-g"] : []) + [appURL.path]
            + (arguments.isEmpty ? [] : ["--args"] + arguments)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        NSApp.terminate(nil)
    }

    @discardableResult
    private static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: "\(URL(fileURLWithPath: path).lastPathComponent) が失敗しました（終了コード \(process.terminationStatus)）。")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
