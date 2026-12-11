import AppKit
import AudioToolbox
import CoreAudio
import OtowakeCore

// 音を出しているプロセスと出力先の様子を表示する（調べもの用。音には何もしない）

print("== 出力先")
if let device = OutputDevice.current() {
    print("名前: \(device.name)  UID: \(device.uid)  ID: \(device.id)")
    let volume = SystemVolume.read(device)
    print("全体の音量: \(volume.map { String(format: "%.3f", $0.level) } ?? "なし")  消音: \(volume?.muted ?? false)  変えられる: \(SystemVolume.canSet(device))")
    print("出力のチャンネル: \(CA.channelsPerBuffer(device.id, scope: kAudioObjectPropertyScopeOutput))  入力のチャンネル: \(CA.channelsPerBuffer(device.id, scope: kAudioObjectPropertyScopeInput))")
    let curve = VolumeCurve(device: device)
    print("音量の目盛り（dB）: \(curve.isFromDevice ? "機器から" : "目安の式")")
    for scalar in stride(from: 0.0, through: 1.0, by: 0.125) {
        print(String(format: "  %.3f → %7.2f dB", scalar, curve.decibels(at: scalar)))
    }
} else {
    print("出力先が見つかりません")
}

print("\n== 音を扱っているプロセス（responsibility 関数: \(ProcessTools.canFindResponsibleProcess ? "あり" : "なし")）")
var apps: [pid_t: String] = [:]
var names: [pid_t: String] = [:]
for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
    if let url = app.bundleURL { apps[app.processIdentifier] = url.path }
    names[app.processIdentifier] = app.localizedName
}
for process in AudioProcessCatalog.all() {
    let owner = ProcessTools.owner(of: process.pid, path: process.path, apps: apps)
    let ownerText = owner.map { "\(names[$0] ?? "?")(\($0))" } ?? "-"
    let responsible = ProcessTools.responsiblePID(of: process.pid).map(String.init) ?? "-"
    print("\(process.isRunningOutput ? "♪" : " ") pid \(process.pid)  \(process.bundleID ?? "(bundle なし)")  [\(process.executableName)]  持ち主: \(ownerText)  responsible: \(responsible)")
}
