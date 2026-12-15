// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import Foundation

/// アプリの版の番号（CFBundleVersion）。
/// 各アプリの scripts/build-app.sh は、もとにしたコミットの日時（UTC）を「20261214.063012」の形で入れる。
/// ピリオドで区切った数を、前から順に比べる（足りない桁は 0 とみなす）。
public struct AppBuild: Comparable, Sendable, CustomStringConvertible {
    public let components: [Int]
    public let text: String

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...12).contains(part.count), part.allSatisfy({ ("0"..."9").contains($0) }), let number = Int(part) else { return nil }
            numbers.append(number)
        }
        components = numbers
        self.text = text
    }

    public static func < (a: AppBuild, b: AppBuild) -> Bool {
        for index in 0..<max(a.components.count, b.components.count) {
            let x = index < a.components.count ? a.components[index] : 0
            let y = index < b.components.count ? b.components[index] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: AppBuild, b: AppBuild) -> Bool {
        !(a < b) && !(b < a)
    }

    /// 版の番号がコミットの日時の形（yyyyMMdd.HHmmss、UTC）なら、その日時
    public var date: Date? {
        guard text.count == 15, components.count == 2 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd.HHmmss"
        return formatter.date(from: text)
    }

    public var description: String { text }
}

/// GitHub の Release に上げた版の1つ
public struct ReleaseCandidate: Equatable, Sendable {
    public let tag: String
    public let build: AppBuild
    public let title: String
    /// Release に書いた説明（変わったこと）
    public let notes: String
    public let publishedAt: Date?
    /// zip を取りに行く API の URL（Accept: application/octet-stream で取る）
    public let assetURL: URL
    public let assetSize: Int
    /// ブラウザで開く Release のページ
    public let pageURL: URL?

    public init(tag: String, build: AppBuild, title: String, notes: String, publishedAt: Date?, assetURL: URL, assetSize: Int, pageURL: URL?) {
        self.tag = tag
        self.build = build
        self.title = title
        self.notes = notes
        self.publishedAt = publishedAt
        self.assetURL = assetURL
        self.assetSize = assetSize
        self.pageURL = pageURL
    }
}

/// GitHub の Release から新しい版を選ぶ。
/// 各アプリの scripts/release.sh は、タグを「mac-版の番号」にして、zip（例：InputHub.zip）を付けた Release を作る。
public struct ReleaseFeed: Sendable {
    public static let tagPrefix = "mac-"
    public static let defaultAPI = URL(string: "https://api.github.com")!

    /// Release に付ける zip の名前（例：InputHub.zip）
    public let assetName: String
    /// zip の中のアプリの名前（例：InputHub.app）
    public let appBundleName: String

    public init(assetName: String, appBundleName: String) {
        self.assetName = assetName
        self.appBundleName = appBundleName
    }

    public enum FeedError: Error, Equatable {
        case invalidResponse
    }

    /// 「owner/name」の形か
    public static func isValidRepository(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".."
                && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
        }
    }

    /// Release の一覧を取る URL（新しい順に 30 件）
    public static func releasesURL(repository: String, api: URL = defaultAPI) -> URL? {
        guard isValidRepository(repository) else { return nil }
        var components = URLComponents(url: api.appendingPathComponent("repos/\(repository)/releases"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "per_page", value: "30")]
        return components?.url
    }

    /// GitHub の「Release の一覧」（GET /repos/{owner}/{repo}/releases）の返事から、いちばん新しい版を選ぶ。
    /// 下書き・試験版（prerelease）・タグが mac- で始まらないもの・zip が付いていない（上げ終わっていない）ものは除く。
    public func newestRelease(inGitHubResponse data: Data) throws -> ReleaseCandidate? {
        let releases: [GitHubRelease]
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            releases = try decoder.decode([GitHubRelease].self, from: data)
        } catch {
            throw FeedError.invalidResponse
        }
        let dateParser = ISO8601DateFormatter()
        return releases
            .compactMap { release -> ReleaseCandidate? in
                guard release.draft != true, release.prerelease != true, release.tagName.hasPrefix(Self.tagPrefix),
                      let build = AppBuild(String(release.tagName.dropFirst(Self.tagPrefix.count))),
                      let asset = release.assets?.first(where: { $0.name == assetName && ($0.state ?? "uploaded") == "uploaded" }),
                      let assetURL = URL(string: asset.url), assetURL.scheme == "https" || assetURL.scheme == "http"
                else { return nil }
                let title = release.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return ReleaseCandidate(
                    tag: release.tagName,
                    build: build,
                    title: title.isEmpty ? release.tagName : title,
                    notes: release.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                    publishedAt: release.publishedAt.flatMap { dateParser.date(from: $0) },
                    assetURL: assetURL,
                    assetSize: asset.size ?? 0,
                    pageURL: release.htmlUrl.flatMap(URL.init(string:))
                )
            }
            .max { $0.build < $1.build }
    }

    /// current より新しい版があれば、その版（current が読めない開発版なら、いちばん新しい版）
    public func update(inGitHubResponse data: Data, current: AppBuild?) throws -> ReleaseCandidate? {
        guard let newest = try newestRelease(inGitHubResponse: data) else { return nil }
        if let current, newest.build <= current { return nil }
        return newest
    }

    /// zip の中のパスが、アプリ（appBundleName）の中だけを指していて、展開先の外へ出ないか
    public func isAcceptableArchiveEntry(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.first.map(String.init) == appBundleName else { return false }
        return !parts.contains("..") && !parts.contains(".")
    }

    private struct GitHubRelease: Decodable {
        var tagName: String
        var name: String?
        var body: String?
        var draft: Bool?
        var prerelease: Bool?
        var publishedAt: String?
        var htmlUrl: String?
        var assets: [GitHubAsset]?
    }

    private struct GitHubAsset: Decodable {
        var name: String
        var size: Int?
        var url: String
        var state: String?
    }
}
