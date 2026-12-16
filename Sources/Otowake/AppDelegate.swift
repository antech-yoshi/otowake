import AppCommon
import AppKit
import OtowakeCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let mixer = Mixer()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var signalSources: [DispatchSourceSignal] = []
    private var sync: SettingsSync?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("起動しました（\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "開発版")、版 \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")）")
        AppCommon.configure(
            AppIdentity(
                displayName: "おとわけ", appBundleName: "Otowake.app", assetName: "Otowake.zip",
                supportFolderName: "Otowake", settingsName: "Otowake"
            ),
            log: Log.write
        )

        let image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "おとわけ")
        image?.isTemplate = true
        statusItem.button?.image = image
        // アイコンにはヒント（toolTip）を付けない。macOS 27.2 では、メニューバーのアイコンのヒントが画面に残り、付け直すとポインターの位置へ移って、画面の途中に出たままになることがあるため
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)

        let host = NSHostingController(rootView: MixerView(mixer: mixer, quit: { NSApp.terminate(nil) }))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient

        mixer.start()
        startSync()
        Updater.shared.start()

        // kill やログアウトで終わるときも、アプリの音を元に戻してから終わる
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    /// アプリごとの音量の設定を、iCloud Drive でほかの Mac と同じにする
    private func startSync() {
        let mixer = self.mixer
        let sync = SettingsSync(
            snapshot: { try? JSONEncoder().encode(SyncedSettings(appVolumes: mixer.settings)) },
            apply: { data in
                let settings = try JSONDecoder().decode(SyncedSettings.self, from: data)
                mixer.replaceSettings(settings.appVolumes)
            },
            isPristine: { mixer.settings.isEmpty }
        )
        mixer.onSettingsChanged = { [weak sync] in sync?.localDidChange() }
        sync.start()
        self.sync = sync
    }

    /// iCloud Drive の「Mac アプリの設定/Otowake.json」に置く設定（どの Mac でも同じにしてよいもの）
    private struct SyncedSettings: Codable {
        /// アプリ（バンドル ID）ごとの音量
        var appVolumes: [String: AppVolumeSetting]
    }

    func applicationWillTerminate(_ notification: Notification) {
        mixer.stopAll()
        Log.write("終了しました")
        Log.flush()
    }

    /// もう一度開かれたら（Spotlight など）、画面を出す
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return false
    }

    /// otowake://set?app=<バンドルID>&volume=<0〜100>・mute・unmute・reset・open・dump
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "otowake" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let app = query.first { $0.name == "app" }?.value
            switch (url.host, app) {
            case let ("set", app?):
                if let volume = query.first(where: { $0.name == "volume" })?.value.flatMap(Double.init) {
                    mixer.setLevel(volume / 100, for: app)
                } else {
                    Log.write("volume がありません：\(url.absoluteString)")
                }
            case let ("mute", app?):
                if !(mixer.settings[app]?.isSilent ?? false) { mixer.toggleMute(app) }
            case let ("unmute", app?):
                if mixer.settings[app]?.isSilent ?? false { mixer.toggleMute(app) }
            case let ("reset", app?):
                mixer.reset(app)
            case ("open", _):
                showPopover()
            case ("dump", _):
                mixer.refresh()
                mixer.dump()
            case ("snapshot", _):
                showPopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.saveSnapshot() }
            default:
                Log.write("分からない URL です：\(url.absoluteString)")
            }
        }
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    /// 画面の見た目を確かめるため、開いている画面を記録と同じフォルダへ画像で書き出す（otowake://snapshot）
    private func saveSnapshot() {
        guard let view = popover.contentViewController?.view,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let url = Log.url.deletingLastPathComponent().appendingPathComponent("snapshot.png")
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
        Log.write("画面を書き出しました：\(url.path)")
    }

    private func showPopover() {
        guard let button = statusItem.button, !popover.isShown else { return }
        mixer.recheckPermission()
        mixer.refresh()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
    }
}
