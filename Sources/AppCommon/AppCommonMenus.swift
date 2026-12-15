// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import AppKit
import SwiftUI

/// メニューに足す項目（アップデートと、設定の同期）。メニューを開くたびに作り直すメニューで使う
@MainActor
public enum AppCommonMenu {
    /// 「アップデートを確認…」
    public static func updateItem() -> NSMenuItem {
        let item = NSMenuItem(title: "アップデートを確認…", action: #selector(AppCommonMenuActions.checkForUpdates(_:)), keyEquivalent: "")
        item.target = AppCommonMenuActions.shared
        item.isEnabled = Updater.shared.canCheck
        return item
    }

    /// 「設定の同期」（中に、iCloud Drive で同期する・いまの状態・書き出す・読み込む）。SettingsSync を作っていなければ nil
    public static func syncItem() -> NSMenuItem? {
        guard let sync = SettingsSync.shared else { return nil }
        let menu = NSMenu(title: "設定の同期")
        menu.autoenablesItems = false
        let toggle = item("iCloud Drive で同期する", #selector(AppCommonMenuActions.toggleSync(_:)))
        toggle.state = sync.isEnabled ? .on : .off
        menu.addItem(toggle)
        let status = item(sync.menuStatusText, #selector(AppCommonMenuActions.showSyncStatus(_:)))
        status.toolTip = sync.statusText
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(item("設定を書き出す…", #selector(AppCommonMenuActions.exportSettings(_:))))
        menu.addItem(item("設定を読み込む…", #selector(AppCommonMenuActions.importSettings(_:))))
        let parent = NSMenuItem(title: "設定の同期", action: nil, keyEquivalent: "")
        parent.submenu = menu
        return parent
    }

    private static func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = AppCommonMenuActions.shared
        item.isEnabled = true
        return item
    }
}

@MainActor
final class AppCommonMenuActions: NSObject {
    static let shared = AppCommonMenuActions()

    @objc func checkForUpdates(_ sender: Any?) {
        Updater.shared.checkNow()
    }

    @objc func toggleSync(_ sender: Any?) {
        guard let sync = SettingsSync.shared else { return }
        sync.setEnabled(!sync.isEnabled)
    }

    @objc func showSyncStatus(_ sender: Any?) {
        SettingsSync.shared?.showStatus()
    }

    @objc func exportSettings(_ sender: Any?) {
        SettingsSync.shared?.exportSettings()
    }

    @objc func importSettings(_ sender: Any?) {
        SettingsSync.shared?.importSettings()
    }
}

/// SwiftUI の Menu の中に置く項目（例：Menu { AppCommonMenuContent() } label: { Image(systemName: "ellipsis.circle") }）
public struct AppCommonMenuContent: View {
    @ObservedObject private var updater = Updater.shared

    public init() {}

    public var body: some View {
        Button("アップデートを確認…") { updater.checkNow() }
            .disabled(!updater.canCheck)
        if let sync = SettingsSync.shared {
            Divider()
            SyncMenuContent(sync: sync)
        }
    }
}

private struct SyncMenuContent: View {
    @ObservedObject var sync: SettingsSync

    var body: some View {
        Toggle("iCloud Drive で設定を同期", isOn: Binding(get: { sync.isEnabled }, set: { sync.setEnabled($0) }))
        Button(sync.menuStatusText) { sync.showStatus() }
        Button("設定を書き出す…") { sync.exportSettings() }
        Button("設定を読み込む…") { sync.importSettings() }
    }
}
