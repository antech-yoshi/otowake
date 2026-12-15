// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import Foundation

/// iCloud Drive に置く設定のファイル。「設定を書き出す…」で作るファイルも同じ形。
///
///     {
///       "app" : "InputHub",            ← どのアプリの設定か
///       "format" : 1,                  ← このファイルの形の版
///       "savedAt" : "2026-12-15T05:12:00.123Z",
///       "savedBy" : "Mac mini",        ← 保存した Mac の名前
///       "settingsVersion" : 1,         ← アプリの設定の形の版（アプリが決める。無ければ 1）
///       "settings" : { … }             ← アプリの設定（ほかの Mac でも使えるものだけ）
///     }
public struct SyncDocument: Equatable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var app: String
    public var savedAt: Date
    public var savedBy: String
    /// アプリの設定の形の版。これより小さい版しか知らないアプリは、この設定を読まず、上書きもしない
    public var settingsVersion: Int
    /// アプリの設定（鍵を並べ替えた JSON。比べるときは、この形どうしで比べる）
    public var settings: Data

    public init(
        app: String, savedAt: Date, savedBy: String, settings: Data,
        settingsVersion: Int = 1, format: Int = SyncDocument.currentFormat
    ) {
        self.format = format
        self.app = app
        self.savedAt = savedAt
        self.savedBy = savedBy
        self.settingsVersion = settingsVersion
        self.settings = settings
    }

    public enum ReadError: Error, Equatable {
        /// JSON として読めない・形が違う
        case unreadable
        /// 新しい版のアプリが保存した（この版では読めない）
        case newerFormat(Int)
    }

    /// アプリの設定の JSON（オブジェクト）を、比べられる形（鍵を並べ替え、空白を除いたもの）にする
    public static func canonical(_ json: Data) throws -> Data {
        guard case let .object(object)? = try? JSONDecoder().decode(JSONValue.self, from: json) else { throw ReadError.unreadable }
        return try encoder(pretty: false).encode(JSONValue.object(object))
    }

    public func encoded() throws -> Data {
        let settingsValue = try JSONDecoder().decode(JSONValue.self, from: settings)
        let file = File(
            app: app, format: format, savedAt: Self.dateFormatter.string(from: savedAt), savedBy: savedBy,
            settingsVersion: settingsVersion, settings: settingsValue
        )
        return try Self.encoder(pretty: true).encode(file)
    }

    public static func decode(_ data: Data) throws -> SyncDocument {
        guard let file = try? JSONDecoder().decode(LooseFile.self, from: data), let app = file.app, let format = file.format else {
            throw ReadError.unreadable
        }
        guard format <= currentFormat else { throw ReadError.newerFormat(format) }
        guard case let .object(object)? = file.settings, let settings = try? encoder(pretty: false).encode(JSONValue.object(object)) else {
            throw ReadError.unreadable
        }
        let savedAt = file.savedAt.flatMap(parseDate) ?? .distantPast
        return SyncDocument(
            app: app, savedAt: savedAt, savedBy: file.savedBy ?? "", settings: settings,
            settingsVersion: file.settingsVersion ?? 1, format: format
        )
    }

    private struct File: Encodable {
        var app: String
        var format: Int
        var savedAt: String
        var savedBy: String
        var settingsVersion: Int
        var settings: JSONValue
    }

    private struct LooseFile: Decodable {
        var app: String?
        var format: Int?
        var savedAt: String?
        var savedBy: String?
        var settingsVersion: Int?
        var settings: JSONValue?
    }

    private static func encoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func parseDate(_ text: String) -> Date? {
        if let date = dateFormatter.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}

/// どんな形の JSON でも、そのまま読んで書き直すための入れ物（数は、いちばん短い書き方で書く。例：0.3）
enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "JSON として読めません")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

/// この Mac の設定と iCloud の設定を比べて、どちらへ合わせるかを決める（画面やファイルに触れない、決めるだけの部分）。
public enum SyncPlanner {
    public enum Action: Equatable {
        /// 同じ（何もしない）
        case none
        /// この Mac の設定を iCloud に書く
        case upload
        /// iCloud の設定をこの Mac に入れる
        case download
        /// この Mac で初めて同期するのに、両方に違う設定がある（どちらを使うか、利用者に聞く）
        case askFirstTime
        /// iCloud にまだ設定が無く、この Mac の設定も初めのまま（書かずに、ほかの Mac の設定が届くのを待つ）。
        /// 新しい Mac で、iCloud のファイルが届く前にアプリを起動しても、初めのままの設定でほかの Mac の設定を上書きしないため
        case wait
    }

    /// - Parameters:
    ///   - local: この Mac のいまの設定
    ///   - remote: iCloud の設定（ファイルが無ければ nil）
    ///   - base: この Mac が最後に iCloud と合わせたときの設定（初めてなら nil）
    ///   - remoteSavedAt: iCloud の設定を保存した時刻
    ///   - localChangedAt: この Mac で最後に設定を変えた時刻（合わせたあとに変えていなければ nil）
    ///   - localIsPristine: この Mac の設定が、まだ何も変えていない初めの状態か
    public static func decide(
        local: Data, remote: Data?, base: Data?, remoteSavedAt: Date?, localChangedAt: Date?, localIsPristine: Bool
    ) -> Action {
        guard let remote else { return localIsPristine ? .wait : .upload }
        if remote == local { return .none }
        guard let base else { return localIsPristine ? .download : .askFirstTime }
        switch (local != base, remote != base) {
        case (false, true): return .download
        case (true, false): return .upload
        case (true, true):
            // 両方の Mac で変えた：あとで変えたほうを使う
            return (remoteSavedAt ?? .distantPast) > (localChangedAt ?? .distantPast) ? .download : .upload
        case (false, false): return .none
        }
    }
}
