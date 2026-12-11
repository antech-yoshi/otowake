import Foundation

/// アプリごとの音量の設定を保存する（アプリを閉じて開き直しても、Otowake を再起動しても残る）。
/// キーはアプリのバンドル ID（例：com.google.Chrome）
public final class SettingsStore {
    private let defaults: UserDefaults
    private let key: String
    public private(set) var settings: [String: AppVolumeSetting]

    public init(defaults: UserDefaults = .standard, key: String = "appVolumes") {
        self.defaults = defaults
        self.key = key
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: AppVolumeSetting].self, from: data) {
            settings = decoded
        } else {
            settings = [:]
        }
    }

    public subscript(appKey: String) -> AppVolumeSetting? {
        get { settings[appKey] }
        set {
            if let newValue, !newValue.isDefault {
                settings[appKey] = newValue
            } else {
                settings[appKey] = nil
            }
            save()
        }
    }

    public func removeAll() {
        settings = [:]
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }
}
