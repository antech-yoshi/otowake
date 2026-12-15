// このフォルダーは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
import AppKit
import SwiftUI

/// 新しい版の知らせ。画面の右上に出す小さなパネル。
/// 自分から確かめたとき以外は前に出すだけで、キー入力は奪わない（ほかのアプリで打っている文字がパネルへ行かないように）。
@MainActor
final class UpdatePanel: NSObject, NSWindowDelegate {
    static let shared = UpdatePanel()

    private var panel: NSPanel?
    /// パネルの右上の角（中身の大きさが変わっても、ここに合わせる）
    private var topRight: NSPoint?

    func show(activate: Bool) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible {
            panel.layoutIfNeeded()
            let visible = targetScreen.visibleFrame
            topRight = NSPoint(x: visible.maxX - 16, y: visible.maxY - 16)
            fitToTopRight()
        }
        if activate {
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFront(nil)
        }
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 140),
            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered, defer: true
        )
        panel.title = "\(AppCommon.identity.displayName)のアップデート"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let content = NSHostingController(rootView: UpdateView(updater: .shared))
        content.sizingOptions = [.preferredContentSize]
        panel.contentViewController = content
        panel.delegate = self
        return panel
    }

    /// 前面のウインドウがある画面（無ければメインの画面）
    private var targetScreen: NSScreen {
        NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func fitToTopRight() {
        guard let panel, let topRight else { return }
        let frame = panel.frame
        let origin = NSPoint(x: topRight.x - frame.width, y: topRight.y - frame.height)
        if abs(frame.minX - origin.x) > 0.5 || abs(frame.minY - origin.y) > 0.5 {
            panel.setFrameOrigin(origin)
        }
    }

    func windowDidResize(_ notification: Notification) {
        fitToTopRight()
    }

    func windowDidMove(_ notification: Notification) {
        // 利用者が動かしたら、そこを新しい右上の角にする
        guard let panel else { return }
        topRight = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
    }

    func windowWillClose(_ notification: Notification) {
        Updater.shared.panelClosed()
    }
}

private struct UpdateView: View {
    @ObservedObject var updater: Updater

    private var name: String { AppCommon.identity.displayName }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 8) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var content: some View {
        switch updater.phase {
        case .idle:
            EmptyView()
        case .checking:
            Text("新しい版を確かめています…").font(.headline)
            ProgressView().progressViewStyle(.linear)
        case .upToDate:
            Text("いまの版がいちばん新しい版です").font(.headline)
            Text(updater.currentLabel).foregroundStyle(.secondary)
            buttons {
                Spacer()
                Button("OK") { updater.close() }.keyboardShortcut(.defaultAction)
            }
        case let .available(release):
            Text("\(name)の新しい版があります").font(.headline)
            Text("\(Updater.label(for: release.build))（いまは \(updater.currentLabel)）")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !release.notes.isEmpty {
                Text(release.notes)
                    .font(.callout)
                    .lineLimit(10)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            buttons {
                if let page = release.pageURL {
                    Button("GitHub で見る") { NSWorkspace.shared.open(page) }
                }
                Spacer()
                Button("あとで") { updater.later() }
                Button("更新して再起動") { updater.install() }.keyboardShortcut(.defaultAction)
            }
        case .downloading:
            Text("新しい版を取ってきています…").font(.headline)
            ProgressView().progressViewStyle(.linear)
        case .installing:
            Text("新しい版に入れ替えています…").font(.headline)
            ProgressView().progressViewStyle(.linear)
        case let .failed(title, message):
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            buttons {
                Spacer()
                Button("閉じる") { updater.close() }.keyboardShortcut(.defaultAction)
            }
        case .updated:
            Text("\(name)を新しい版に更新しました").font(.headline)
            Text(updater.currentLabel).foregroundStyle(.secondary)
            buttons {
                Spacer()
                Button("OK") { updater.close() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func buttons<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack {
            content()
        }
        .padding(.top, 4)
    }
}
