import XCTest
import CoreAudio
@testable import OtowakeCore

final class VolumeMathTests: XCTestCase {
    /// Mac mini の内蔵スピーカーと同じ目盛り（0〜1 が -63.5〜0 dB にまっすぐ対応）
    private let speaker = VolumeCurve(table: (0...100).map { -63.5 + 63.5 * Double($0) / 100 })

    func testUnsetAppFollowsMaster() {
        XCTAssertEqual(VolumeMath.displayLevel(master: 0.6, setting: nil), 0.6)
        XCTAssertEqual(VolumeMath.action(master: 0.6, setting: nil, curve: speaker), .none)
    }

    func testDragBelowMasterStoresRatio() {
        let result = VolumeMath.drag(to: 0.3, master: 0.6, canRaiseMaster: true)
        XCTAssertNil(result.master)
        XCTAssertEqual(result.setting?.relative ?? 0, 0.5, accuracy: 1e-9)
        XCTAssertEqual(VolumeMath.displayLevel(master: 0.6, setting: result.setting), 0.3, accuracy: 1e-9)
        // 全体を上げると、割合を保ったまま一緒に上がる
        XCTAssertEqual(VolumeMath.displayLevel(master: 0.8, setting: result.setting), 0.4, accuracy: 1e-9)
    }

    func testDragAboveMasterRaisesMasterAndResyncs() {
        let result = VolumeMath.drag(to: 0.9, master: 0.6, canRaiseMaster: true)
        XCTAssertEqual(result.master, 0.9)
        XCTAssertNil(result.setting)
    }

    func testDragToMasterResyncs() {
        XCTAssertNil(VolumeMath.drag(to: 0.6, master: 0.6, canRaiseMaster: true).setting)
    }

    func testDragWithoutMasterControlUsesAbsoluteLevel() {
        let result = VolumeMath.drag(to: 0.4, master: 1, canRaiseMaster: false)
        XCTAssertNil(result.master)
        XCTAssertEqual(result.setting?.relative ?? 0, 0.4, accuracy: 1e-9)
    }

    func testDragToZeroMutes() {
        let result = VolumeMath.drag(to: 0, master: 0.6, canRaiseMaster: true)
        XCTAssertEqual(VolumeMath.action(master: 0.6, setting: result.setting, curve: speaker), .mute)
    }

    func testMuteKeepsRelativeForLater() {
        let setting = AppVolumeSetting(relative: 0.5, muted: true)
        XCTAssertEqual(VolumeMath.displayLevel(master: 0.8, setting: setting), 0)
        XCTAssertEqual(VolumeMath.action(master: 0.8, setting: setting, curve: speaker), .mute)
        XCTAssertFalse(setting.isDefault)
        XCTAssertFalse(AppVolumeSetting(relative: 1, muted: true).isDefault)
        XCTAssertTrue(AppVolumeSetting(relative: 1, muted: false).isDefault)
    }

    func testMuteButton() {
        // 鳴っているときに押すと消音、もう一度押すと元の割合に戻る
        let half = AppVolumeSetting(relative: 0.5)
        XCTAssertEqual(half.toggledMute(), AppVolumeSetting(relative: 0.5, muted: true))
        XCTAssertEqual(half.toggledMute().toggledMute(), half)
        // つまみをいちばん左にしてあれば、押すと「全体と同じ」に戻る
        let zero = AppVolumeSetting(relative: 0)
        XCTAssertTrue(zero.isSilent)
        XCTAssertTrue(zero.toggledMute().isDefault)
        XCTAssertTrue(AppVolumeSetting(relative: 0, muted: true).toggledMute().isDefault)
    }

    /// 鳴らす大きさは「全体の音量をつまみの位置まで下げたとき」と同じ
    func testGainMatchesLoweringMasterToThatLevel() {
        // 全体 80%（-12.7 dB）で、アプリを 40%（-38.1 dB）にする → 25.4 dB 下げる
        let setting = AppVolumeSetting(relative: 0.5)
        guard case let .gain(gain) = VolumeMath.action(master: 0.8, setting: setting, curve: speaker) else {
            return XCTFail("倍率になるはず")
        }
        XCTAssertEqual(20 * log10(Double(gain)), -25.4, accuracy: 0.01)
    }

    func testGainNeverExceedsOne() {
        for relative in stride(from: 0.05, through: 0.99, by: 0.05) {
            for master in stride(from: 0.05, through: 1.0, by: 0.05) {
                guard case let .gain(gain) = VolumeMath.action(master: master, setting: AppVolumeSetting(relative: relative), curve: speaker) else {
                    return XCTFail("倍率になるはず")
                }
                XCTAssertGreaterThanOrEqual(gain, 0)
                XCTAssertLessThanOrEqual(gain, 1)
            }
        }
    }

    func testCurveInterpolatesAndHandlesZero() {
        XCTAssertEqual(speaker.decibels(at: 0.5), -31.75, accuracy: 1e-9)
        XCTAssertEqual(speaker.decibels(at: 1), 0, accuracy: 1e-9)
        XCTAssertEqual(speaker.amplitude(at: 1), 1, accuracy: 1e-9)
        XCTAssertGreaterThan(speaker.amplitude(at: 0.001), 0)
        var table: [Double] = (0...100).map { -63.5 + 63.5 * Double($0) / 100 }
        table[0] = -Double.infinity
        let silentAtZero = VolumeCurve(table: table)
        XCTAssertEqual(silentAtZero.amplitude(at: 0), 0)
        XCTAssertGreaterThan(silentAtZero.amplitude(at: 0.005), 0)
        XCTAssertLessThan(silentAtZero.amplitude(at: 0.005), silentAtZero.amplitude(at: 0.01))
    }
}

final class SettingsStoreTests: XCTestCase {
    func testSettingsSurviveReload() throws {
        let suite = "OtowakeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        store["com.apple.ScreenContinuity"] = AppVolumeSetting(relative: 1, muted: true)
        store["com.google.Chrome"] = AppVolumeSetting(relative: 0.4)
        // 全体と同じ設定は保存しない
        store["com.apple.Music"] = AppVolumeSetting(relative: 1)

        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded["com.apple.ScreenContinuity"], AppVolumeSetting(relative: 1, muted: true))
        XCTAssertEqual(reloaded["com.google.Chrome"]?.relative ?? 0, 0.4, accuracy: 1e-9)
        XCTAssertNil(reloaded["com.apple.Music"])

        reloaded["com.google.Chrome"] = nil
        XCTAssertNil(SettingsStore(defaults: defaults)["com.google.Chrome"])
    }
}

final class RendererLayoutTests: XCTestCase {
    func testStereoTapIntoStereoSpeaker() throws {
        let layout = try XCTUnwrap(Renderer.Layout(inputs: [2], outputs: [2], tapChannels: 2, tapNonInterleaved: false))
        XCTAssertEqual(layout.left.buffer, 0)
        XCTAssertEqual(layout.right.offset, 1)
        XCTAssertEqual(layout.outRight?.offset, 1)
    }

    func testDeviceWithOwnInputPutsTapLast() throws {
        // マイク付きの機器：入力の先頭は機器自身のマイク、タップは最後
        let layout = try XCTUnwrap(Renderer.Layout(inputs: [1, 2], outputs: [2], tapChannels: 2, tapNonInterleaved: false))
        XCTAssertEqual(layout.left.buffer, 1)
        XCTAssertEqual(layout.right.buffer, 1)
    }

    func testNonInterleavedOutput() throws {
        let layout = try XCTUnwrap(Renderer.Layout(inputs: [1, 1], outputs: [1, 1], tapChannels: 2, tapNonInterleaved: true))
        XCTAssertEqual(layout.left.buffer, 0)
        XCTAssertEqual(layout.right.buffer, 1)
        XCTAssertEqual(layout.outRight?.buffer, 1)
    }

    func testMonoOutputMixesDown() throws {
        let layout = try XCTUnwrap(Renderer.Layout(inputs: [2], outputs: [1], tapChannels: 2, tapNonInterleaved: false))
        XCTAssertNil(layout.outRight)
    }

    func testRenderAppliesGain() throws {
        let layout = try XCTUnwrap(Renderer.Layout(inputs: [2], outputs: [2], tapChannels: 2, tapNonInterleaved: false))
        let renderer = Renderer(layout: layout, gain: 0.5)
        let frames = 4
        var input: [Float] = [1, -1, 0.5, -0.5, 1, 1, 0, 0]
        var output = [Float](repeating: 9, count: frames * 2)
        input.withUnsafeMutableBytes { inBytes in
            output.withUnsafeMutableBytes { outBytes in
                var inList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(inBytes.count), mData: inBytes.baseAddress))
                var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outBytes.count), mData: outBytes.baseAddress))
                renderer.render(input: &inList, output: &outList)
            }
        }
        XCTAssertEqual(output, [0.5, -0.5, 0.25, -0.25, 0.5, 0.5, 0, 0])
        XCTAssertEqual(renderer.peak.pointee, 1)
    }
}
