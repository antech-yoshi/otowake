import AppKit
import Combine
import CoreAudio
import OtowakeCore

/// 一覧の1行（アプリ、またはアプリに属さない音）
struct MixerRow: Identifiable {
    /// 設定を保存するときのキー（バンドル ID など）
    let id: String
    let name: String
    let icon: NSImage
    /// 音を出しているプロセス（Core Audio のプロセスオブジェクト）
    let processes: [AudioObjectID]
    let isPlaying: Bool
}

/// 音量の状態をまとめて持ち、アプリの音を消す・小さくする仕組み（AppTap）を付け外しする
@MainActor
final class Mixer: ObservableObject {
    @Published private(set) var device: OutputDevice?
    /// Mac 全体の音量。音量を持たない出力先では nil
    @Published private(set) var master: SystemVolume.State?
    @Published private(set) var apps: [MixerRow] = []
    /// アプリに属さない音（いま鳴っているものと、設定したものだけ）
    @Published private(set) var others: [MixerRow] = []
    @Published private(set) var settings: [String: AppVolumeSetting]
    @Published private(set) var permission: AudioCapturePermission.Status
    /// 直近の失敗（表示用）
    @Published private(set) var problem: String?

    private let store = SettingsStore()
    private var curve = VolumeCurve(device: nil)
    private var taps: [String: AppTap] = [:]
    /// 一覧に出していないものも含めた、音を出しているもの全部
    private var allRows: [String: MixerRow] = [:]
    private let systemWatcher = PropertyWatcher(queue: .main)
    private var volumeWatcher: AnyObject?
    private var processWatcher: PropertyWatcher?
    private var watchedProcesses: [AudioObjectID] = []
    private var refreshScheduled = false
    private var askedPermission = false
    private let ownPID = getpid()

    init() {
        settings = store.settings
        permission = AudioCapturePermission.status
    }

    var masterLevel: Double { master?.level ?? 1 }
    var canChangeMaster: Bool { device.map(SystemVolume.canSet) ?? false }

    func start() {
        systemWatcher.watch(CA.system, CA.address(kAudioHardwarePropertyDefaultOutputDevice)) { [weak self] in
            MainActor.assumeIsolated { self?.outputDeviceChanged() }
        }
        systemWatcher.watch(CA.system, CA.address(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        Log.write("アプリの持ち主を調べる関数：\(ProcessTools.canFindResponsibleProcess ? "あり" : "なし")、許可：\(permission)")
        if !settings.isEmpty {
            Log.write("保存されている設定：" + settings.map { "\($0.key)=\(Self.describe($0.value))" }.sorted().joined(separator: "、"))
        }
        outputDeviceChanged()
    }

    /// 終了するときは、すべてのアプリの音を元に戻す
    func stopAll() {
        for tap in taps.values { tap.stop() }
        taps = [:]
    }

    // MARK: - 操作

    func level(of row: MixerRow) -> Double {
        VolumeMath.displayLevel(master: masterLevel, setting: settings[row.id])
    }

    func setMaster(_ level: Double) {
        guard let device, canChangeMaster else { return }
        SystemVolume.set(device, level: level)
        master = SystemVolume.read(device)
        applySettings()
    }

    func toggleMasterMute() {
        guard let device, let master else { return }
        SystemVolume.setMuted(device, !master.muted)
        self.master = SystemVolume.read(device)
    }

    /// アプリのつまみを動かした
    func setLevel(_ level: Double, for key: String) {
        let result = VolumeMath.drag(to: level, master: masterLevel, canRaiseMaster: canChangeMaster)
        if let newMaster = result.master, let device {
            SystemVolume.set(device, level: newMaster)
            master = SystemVolume.read(device)
        }
        update(key, result.setting)
    }

    func toggleMute(_ key: String) {
        update(key, (settings[key] ?? AppVolumeSetting(relative: 1)).toggledMute())
    }

    /// 「全体と同じ」に戻す
    func reset(_ key: String) {
        update(key, nil)
    }

    func resetAll() {
        store.removeAll()
        settings = store.settings
        Log.write("すべての設定を消しました")
        applySettings()
        onSettingsChanged?()
    }

    /// 設定が変わったとき（ほかの Mac と同期するため）
    var onSettingsChanged: (() -> Void)?

    /// 設定をまるごと置き換える（ほかの Mac から届いた設定や、読み込んだ設定）
    func replaceSettings(_ newSettings: [String: AppVolumeSetting]) {
        store.replaceAll(newSettings)
        settings = store.settings
        Log.write("設定を置き換えました：" + (settings.isEmpty ? "なし" : settings.map { "\($0.key)=\(Self.describe($0.value))" }.sorted().joined(separator: "、")))
        applySettings()
        onSettingsChanged?()
    }

    func openPermissionSettings() {
        NSWorkspace.shared.open(AudioCapturePermission.settingsURL)
    }

    /// 画面を開いたときなどに、許可の状態を読み直す
    func recheckPermission() {
        let status = AudioCapturePermission.status
        if status != permission {
            permission = status
            Log.write("許可の状態：\(status)")
            applySettings()
        }
    }

    private func update(_ key: String, _ setting: AppVolumeSetting?) {
        store[key] = setting
        settings = store.settings
        Log.write("\(key)：\(store[key].map(Self.describe) ?? "全体と同じ")")
        applySettings()
        onSettingsChanged?()
    }

    // MARK: - 状態の読み直し

    private func outputDeviceChanged() {
        let device = OutputDevice.current()
        if device != self.device {
            Log.write("出力先：\(device?.name ?? "なし")")
        }
        self.device = device
        curve = VolumeCurve(device: device)
        volumeWatcher = device.map { SystemVolume.observe($0, queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.volumeChanged() }
        } }
        master = device.flatMap(SystemVolume.read)
        // 出力先が変わったら、流し直す先も変える
        stopAll()
        refresh()
    }

    private func volumeChanged() {
        guard let device else { return }
        let state = SystemVolume.read(device)
        guard state != master else { return }
        master = state
        applySettings()
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    /// 起動中のアプリと、音を出しているプロセスを読み直して、一覧とタップを作り直す
    func refresh() {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ownPID
        }
        var appPaths: [pid_t: String] = [:]
        for app in running {
            if let url = app.bundleURL { appPaths[app.processIdentifier] = url.path }
        }

        let processes = AudioProcessCatalog.all().filter { $0.pid != ownPID }
        var byOwner: [pid_t: [AudioProcess]] = [:]
        var unowned: [AudioProcess] = []
        for process in processes {
            if let owner = ProcessTools.owner(of: process.pid, path: process.path, apps: appPaths) {
                byOwner[owner, default: []].append(process)
            } else {
                unowned.append(process)
            }
        }

        var rows: [String: MixerRow] = [:]
        var appKeys: [String] = []
        for app in running {
            let key = app.bundleIdentifier ?? "path:" + (app.bundleURL?.path ?? "pid \(app.processIdentifier)")
            let owned = byOwner[app.processIdentifier] ?? []
            if let existing = rows[key] {
                // 同じアプリが2つ動いているときは1行にまとめる
                rows[key] = MixerRow(id: key, name: existing.name, icon: existing.icon,
                                     processes: existing.processes + owned.map(\.objectID),
                                     isPlaying: existing.isPlaying || owned.contains(where: \.isRunningOutput))
                continue
            }
            appKeys.append(key)
            rows[key] = MixerRow(
                id: key,
                name: app.localizedName ?? key,
                icon: app.icon ?? NSWorkspace.shared.icon(for: .application),
                processes: owned.map(\.objectID),
                isPlaying: owned.contains(where: \.isRunningOutput)
            )
        }

        var otherKeys: [String] = []
        for process in unowned {
            let key = process.bundleID ?? "path:" + (process.path ?? "pid \(process.pid)")
            if let existing = rows[key] {
                rows[key] = MixerRow(id: key, name: existing.name, icon: existing.icon,
                                     processes: existing.processes + [process.objectID],
                                     isPlaying: existing.isPlaying || process.isRunningOutput)
                continue
            }
            otherKeys.append(key)
            rows[key] = MixerRow(id: key, name: Self.displayName(of: process), icon: Self.icon(of: process),
                                 processes: [process.objectID], isPlaying: process.isRunningOutput)
        }

        allRows = rows
        // 音を扱っているアプリを上に、その中は名前順
        apps = appKeys.compactMap { rows[$0] }
            .sorted {
                if $0.processes.isEmpty != $1.processes.isEmpty { return !$0.processes.isEmpty }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        others = otherKeys.compactMap { rows[$0] }
            .filter { $0.isPlaying || settings[$0.id] != nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        watchPlayingState(processes.map(\.objectID))
        applySettings()
    }

    /// 音を出し始めた・止めたを一覧に出すため、プロセスごとに見張る
    private func watchPlayingState(_ ids: [AudioObjectID]) {
        guard ids != watchedProcesses else { return }
        watchedProcesses = ids
        let watcher = PropertyWatcher(queue: .main)
        for id in ids {
            watcher.watch(id, CA.address(kAudioProcessPropertyIsRunningOutput)) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
        }
        processWatcher = watcher
    }

    // MARK: - タップの付け外し

    /// 設定に合わせて、アプリの音を消す・小さくする・元に戻す
    private func applySettings() {
        guard let device else {
            stopAll()
            return
        }

        var wanted: [String: (processes: [AudioObjectID], gain: Float)] = [:]
        for (key, row) in allRows where !row.processes.isEmpty {
            switch VolumeMath.action(master: masterLevel, setting: settings[key], curve: curve) {
            case .none: continue
            case .mute: wanted[key] = (row.processes.sorted(), 0)
            case let .gain(gain): wanted[key] = (row.processes.sorted(), gain)
            }
        }

        for (key, tap) in taps where wanted[key] == nil {
            // あとで「その間に音が来ていたか」を確かめられるよう、受け取った音の最大も残す
            let peak = tap.takeInputPeak()
            tap.stop()
            taps[key] = nil
            Log.write("\(key)：元に戻しました（前回からの最大 \(String(format: "%.4f", peak))）")
        }
        guard !wanted.isEmpty else { return }

        if permission != .granted, !ensurePermission() { return }

        var failures: [String] = []
        for (key, want) in wanted {
            if let tap = taps[key], tap.processes == want.processes, tap.deviceUID == device.uid {
                if tap.gain != want.gain {
                    let wasSilent = tap.gain == 0
                    tap.setGain(want.gain)
                    if wasSilent != (want.gain == 0) { Log.write("\(key)：\(Self.describe(gain: want.gain))") }
                }
                continue
            }
            // 新しいものを作ってから古いものを外す（外した瞬間に元の音が漏れないように）
            do {
                let tap = try AppTap(processes: want.processes, device: device, gain: want.gain, label: key)
                taps[key]?.stop()
                taps[key] = tap
                Log.write("\(key)：\(Self.describe(gain: want.gain))（プロセス \(want.processes.count) 個、\(tap.formatDescription)）")
            } catch {
                failures.append("\(allRows[key]?.name ?? key)：\(error)")
                Log.write("\(key)：うまくいきませんでした \(error)")
            }
        }
        problem = failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    /// 許可がまだ決まっていなければ確認を出す。いま進めてよければ true
    private func ensurePermission() -> Bool {
        switch AudioCapturePermission.status {
        case .granted:
            permission = .granted
            return true
        case .denied:
            permission = .denied
            return false
        case .unknown:
            // 確認の仕組みが使えないときは、とりあえず進める（タップを作るときに macOS が確認を出す）
            guard AudioCapturePermission.isAvailable else { return true }
            guard !askedPermission else { return false }
            askedPermission = true
            Log.write("システムオーディオ録音の許可を求めます")
            AudioCapturePermission.request { [weak self] granted in
                guard let self else { return }
                Log.write("許可の結果：\(granted ? "許可" : "許可されず")")
                permission = AudioCapturePermission.status
                if granted { permission = .granted }
                applySettings()
            }
            return false
        }
    }

    // MARK: - 記録用

    /// いまの状態を記録に書く（otowake://dump）
    func dump() {
        Log.write("出力先：\(device?.name ?? "なし")、全体：\(master.map { String(format: "%.0f%%%@", $0.level * 100, $0.muted ? "（消音）" : "") } ?? "音量なし")、目盛り：\(curve.isFromDevice ? "機器" : "目安")、許可：\(permission)")
        for row in apps + others {
            let tap = taps[row.id]
            let tapText = tap.map { "\(Self.describe(gain: $0.gain)) 前回からの最大 \(String(format: "%.4f", $0.takeInputPeak()))" } ?? "-"
            Log.write("  \(row.isPlaying ? "♪" : " ") \(row.name)（\(row.id)）つまみ \(Int((level(of: row) * 100).rounded()))%、プロセス \(row.processes.count) 個、タップ：\(tapText)")
        }
    }

    static func describe(_ setting: AppVolumeSetting) -> String {
        setting.muted ? "消音（戻すと \(Int((setting.relative * 100).rounded()))%）" : "全体の \(Int((setting.relative * 100).rounded()))%"
    }

    static func describe(gain: Float) -> String {
        gain <= 0 ? "消しています" : String(format: "小さくしています（×%.3f、%.1f dB）", gain, 20 * log10(Double(gain)))
    }

    private static func displayName(of process: AudioProcess) -> String {
        if let bundle = enclosingAppPath(process.path) {
            let name = FileManager.default.displayName(atPath: bundle)
            return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        }
        return process.executableName
    }

    private static func icon(of process: AudioProcess) -> NSImage {
        if let bundle = enclosingAppPath(process.path) {
            return NSWorkspace.shared.icon(forFile: bundle)
        }
        return NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil) ?? NSImage()
    }

    /// 実行ファイルを含む一番外側の .app
    private static func enclosingAppPath(_ path: String?) -> String? {
        guard let path, let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }
}
