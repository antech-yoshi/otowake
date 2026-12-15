import AppCommon
import OtowakeCore
import ServiceManagement
import SwiftUI

/// メニューバーのアイコンを押すと出る画面
struct MixerView: View {
    @ObservedObject var mixer: Mixer
    let quit: () -> Void

    private let rowHeight: CGFloat = 44

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            masterSection
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

            Divider()

            notices

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(mixer.apps) { row in
                        AppRowView(mixer: mixer, row: row).frame(height: rowHeight)
                    }
                    if !mixer.others.isEmpty {
                        Text("アプリ以外の音")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                            .padding(.bottom, 2)
                        ForEach(mixer.others) { row in
                            AppRowView(mixer: mixer, row: row).frame(height: rowHeight)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(height: listHeight)

            Divider()

            footer
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(width: 430)
    }

    private var listHeight: CGFloat {
        let rows = CGFloat(mixer.apps.count + mixer.others.count)
        let header: CGFloat = mixer.others.isEmpty ? 0 : 30
        return min(max(rows * rowHeight + header + 12, rowHeight + 12), 480)
    }

    // MARK: - Mac 全体

    private var masterSection: some View {
        HStack(spacing: 10) {
            Image(systemName: "macmini")
                .font(.system(size: 18))
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("Mac 全体").font(.headline)
                Text(mixer.device?.name ?? "出力先なし")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 140, alignment: .leading)

            if let master = mixer.master {
                Slider(value: Binding(get: { master.level }, set: { mixer.setMaster($0) }), in: 0...1)
                    .controlSize(.small)
                    .disabled(!mixer.canChangeMaster)
                PercentText(value: master.level)
                Button(action: mixer.toggleMasterMute) {
                    Image(systemName: master.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 18)
                }
                .buttonStyle(.borderless)
                .help(master.muted ? "Mac 全体の消音を解く" : "Mac 全体を消音する")
                // アプリの行の「戻す」ボタンのぶん空けて、つまみの長さをそろえる
                Button {} label: { Image(systemName: "arrow.uturn.backward").frame(width: 18) }
                    .buttonStyle(.borderless)
                    .hidden()
            } else {
                Text("この出力先は音量を変えられません")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    // MARK: - お知らせ

    @ViewBuilder
    private var notices: some View {
        if mixer.permission == .denied {
            VStack(alignment: .leading, spacing: 6) {
                Label("アプリごとの音量を変えるには許可が必要です", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("システム設定 →「プライバシーとセキュリティ」→「画面収録とシステムオーディオ録音」の「システムオーディオ録音のみ」で、おとわけをオンにしてください。")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Button("システム設定を開く", action: mixer.openPermissionSettings)
                    .controlSize(.small)
            }
            .padding(14)
            Divider()
        }
        if let problem = mixer.problem {
            Text(problem)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            Divider()
        }
    }

    // MARK: - 下の操作

    private var footer: some View {
        HStack {
            LoginItemToggle()
            Spacer()
            if !mixer.settings.isEmpty {
                Button("すべて全体と同じに戻す", action: mixer.resetAll)
                    .controlSize(.small)
            }
            Menu {
                AppCommonMenuContent()
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("アップデートと、設定の同期")
            Button("終了", action: quit)
                .controlSize(.small)
        }
    }
}

/// アプリ1つぶんの行
struct AppRowView: View {
    @ObservedObject var mixer: Mixer
    let row: MixerRow

    var body: some View {
        let setting = mixer.settings[row.id]
        let isCustom = setting != nil
        let muted = setting?.isSilent ?? false

        HStack(spacing: 10) {
            Image(nsImage: row.icon)
                .resizable()
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(row.name)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if row.isPlaying {
                        Image(systemName: "waveform")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .help("いま音を出しています")
                    }
                }
                Text(caption(setting))
                    .font(.caption2)
                    .foregroundStyle(muted ? .orange : .secondary)
            }
            .frame(width: 140, alignment: .leading)

            Slider(value: Binding(get: { mixer.level(of: row) }, set: { mixer.setLevel($0, for: row.id) }), in: 0...1)
                .controlSize(.small)
                .tint(isCustom ? .accentColor : .gray)
            PercentText(value: mixer.level(of: row))

            Button { mixer.toggleMute(row.id) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(muted ? .orange : .primary)
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help(muted ? "消音を解く" : "このアプリだけ消音する")

            Button { mixer.reset(row.id) } label: {
                Image(systemName: "arrow.uturn.backward")
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help("Mac 全体の音量に戻す")
            .opacity(isCustom ? 1 : 0)
            .disabled(!isCustom)
        }
        .padding(.horizontal, 14)
    }

    private func caption(_ setting: AppVolumeSetting?) -> String {
        guard let setting else { return "全体と同じ" }
        if setting.isSilent { return "消音中" }
        return "全体の \(Int((setting.relative * 100).rounded()))%"
    }
}

struct PercentText: View {
    let value: Double

    var body: some View {
        Text("\(Int((value * 100).rounded()))%")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 34, alignment: .trailing)
    }
}

/// 「ログイン時に開く」
struct LoginItemToggle: View {
    @State private var enabled = SMAppService.mainApp.status == .enabled

    var body: some View {
        Toggle("ログイン時に開く", isOn: Binding(get: { enabled }, set: change))
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .onAppear { enabled = SMAppService.mainApp.status == .enabled }
    }

    private func change(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            Log.write("ログイン時に開く：\(on ? "オン" : "オフ")")
        } catch {
            Log.write("「ログイン時に開く」を切り替えられませんでした：\(error.localizedDescription)")
        }
        enabled = SMAppService.mainApp.status == .enabled
    }
}
