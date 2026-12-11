import AudioToolbox
import CoreAudio
import Foundation

/// 1つのアプリの音を横取りして、消す・小さくして流し直す。
///
/// - 消す：プロセスタップ（音の取り出し口）を「元の音は鳴らさない」設定で作るだけ
/// - 小さくする：同じタップの音を、出力先との「まとめ機器（アグリゲートデバイス）」で受け取り、
///   音量を掛けてから出力先へ流す
///
/// このオブジェクトを手放す（または stop を呼ぶ）と、アプリの音は元どおり鳴る。
/// アプリが落ちたときも、タップとまとめ機器は macOS が片付ける
public final class AppTap {
    public enum Mode: Equatable, Sendable {
        case mute
        /// 0〜1 の倍率で流し直す
        case gain(Float)

        var isMute: Bool { self == .mute }
    }

    public let processes: [AudioObjectID]
    public let deviceUID: String
    public private(set) var mode: Mode
    /// 取り出した音の形式（記録用）
    public private(set) var formatDescription = ""

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var renderer: Renderer?

    public init(processes: [AudioObjectID], device: OutputDevice, mode: Mode, label: String) throws {
        self.processes = processes
        deviceUID = device.uid
        self.mode = mode
        do {
            try start(device: device, label: label)
        } catch {
            stop()
            throw error
        }
    }

    deinit {
        stop()
    }

    /// 消す／小さくするの切り替えは作り直しが要る。倍率の変更だけならここで済む
    public func canApply(_ mode: Mode) -> Bool {
        self.mode.isMute == mode.isMute
    }

    public func setGain(_ gain: Float) {
        guard case .gain = mode, let renderer else { return }
        mode = .gain(gain)
        renderer.target.pointee = min(max(gain, 0), 1)
    }

    /// 取り出した音の大きさ（直近、0〜1 の振幅）。小さくしているときだけ分かる
    public var inputPeak: Float { renderer?.peak.pointee ?? 0 }

    public func stop() {
        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        renderer = nil
    }

    private func start(device: OutputDevice, label: String) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "Otowake \(label)"
        description.isPrivate = true
        // 元の音は出力先へ届けない（このタップがあるあいだ、ずっと）
        description.muteBehavior = .muted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw CoreAudioError("タップの作成", status) }
        self.tapID = tapID

        let format = CA.get(tapID, CA.address(kAudioTapPropertyFormat), as: AudioStreamBasicDescription.self)
        if let format {
            formatDescription = "\(Int(format.mSampleRate))Hz \(format.mChannelsPerFrame)ch"
                + ((format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 ? " 分離" : " 交互")
        }

        guard case let .gain(gain) = mode else { return }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Otowake \(label)",
            kAudioAggregateDeviceUIDKey: "technology.ansung.Otowake.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: device.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: device.uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw CoreAudioError("まとめ機器の作成", status) }
        self.aggregateID = aggregateID

        // まとめ機器の入力は「出力先自身の入力（あれば）→ タップ」の順に並ぶ。タップは最後
        let inputs = CA.channelsPerBuffer(aggregateID, scope: kAudioObjectPropertyScopeInput)
        let outputs = CA.channelsPerBuffer(aggregateID, scope: kAudioObjectPropertyScopeOutput)
        let tapChannels = Int(format?.mChannelsPerFrame ?? 2)
        let tapNonInterleaved = ((format?.mFormatFlags ?? 0) & kAudioFormatFlagIsNonInterleaved) != 0
        guard let layout = Renderer.Layout(inputs: inputs, outputs: outputs, tapChannels: tapChannels, tapNonInterleaved: tapNonInterleaved) else {
            throw CoreAudioError("音の並びの確認（入力 \(inputs)・出力 \(outputs)）", -1)
        }
        let renderer = Renderer(layout: layout, gain: gain)
        self.renderer = renderer

        var procID: AudioDeviceIOProcID?
        // 音の処理は Core Audio の専用スレッドで直接動かす（nil のキュー）
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, input, _, output, _ in
            renderer.render(input: input, output: output)
        }
        guard status == noErr, let procID else { throw CoreAudioError("音の処理の登録", status) }
        ioProcID = procID

        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw CoreAudioError("音の処理の開始", status) }
    }
}

/// 音の処理（Core Audio のスレッドで動く）。ここではメモリ確保やロックをしない
final class Renderer {
    /// あるチャンネルの、どのバッファの何番目か
    struct Channel {
        var buffer: Int
        var offset: Int
    }

    struct Layout {
        var left: Channel
        var right: Channel
        var outLeft: Channel
        /// 出力が 1 チャンネルしかないときは nil（左右を混ぜて出す）
        var outRight: Channel?

        init?(inputs: [Int], outputs: [Int], tapChannels: Int, tapNonInterleaved: Bool) {
            guard !inputs.isEmpty, !outputs.isEmpty, tapChannels > 0 else { return nil }
            if tapNonInterleaved {
                let first = inputs.count - tapChannels
                guard first >= 0 else { return nil }
                left = Channel(buffer: first, offset: 0)
                right = Channel(buffer: tapChannels > 1 ? first + 1 : first, offset: 0)
            } else {
                let last = inputs.count - 1
                let stride = inputs[last]
                guard stride > 0 else { return nil }
                left = Channel(buffer: last, offset: 0)
                right = Channel(buffer: last, offset: stride > 1 ? 1 : 0)
            }
            // 出力は先頭のバッファの 1・2 チャンネル目へ。1 チャンネルずつ分かれた機器なら先頭 2 つへ
            if outputs[0] >= 2 {
                outLeft = Channel(buffer: 0, offset: 0)
                outRight = Channel(buffer: 0, offset: 1)
            } else if outputs.count >= 2, outputs[1] >= 1 {
                outLeft = Channel(buffer: 0, offset: 0)
                outRight = Channel(buffer: 1, offset: 0)
            } else {
                outLeft = Channel(buffer: 0, offset: 0)
                outRight = nil
            }
        }
    }

    let layout: Layout
    /// 目標の倍率（メインスレッドが書き、音のスレッドが読む）
    let target: UnsafeMutablePointer<Float>
    /// 直近の大きさ（音のスレッドが書き、メインスレッドが読む）
    let peak: UnsafeMutablePointer<Float>
    /// いまの倍率（音のスレッドだけが使う）。急に変えるとプツッと鳴るので、少しずつ近づける
    private var current: Float

    init(layout: Layout, gain: Float) {
        self.layout = layout
        target = .allocate(capacity: 1)
        target.initialize(to: min(max(gain, 0), 1))
        peak = .allocate(capacity: 1)
        peak.initialize(to: 0)
        current = target.pointee
    }

    deinit {
        target.deallocate()
        peak.deallocate()
    }

    func render(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>) {
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        guard let left = samples(inputs, layout.left),
              let right = samples(inputs, layout.right),
              let outLeft = samples(outputs, layout.outLeft) else { return }
        let outRight = layout.outRight.flatMap { samples(outputs, $0) }

        var frames = min(left.frames, right.frames, outLeft.frames)
        if let outRight { frames = min(frames, outRight.frames) }
        guard frames > 0 else { return }

        let goal = target.pointee
        var gain = current
        let step = (goal - gain) / Float(frames)
        var loudest: Float = 0
        for frame in 0..<frames {
            gain += step
            let l = left.pointer[frame * left.stride]
            let r = right.pointer[frame * right.stride]
            loudest = max(loudest, abs(l), abs(r))
            if let outRight {
                outLeft.pointer[frame * outLeft.stride] = l * gain
                outRight.pointer[frame * outRight.stride] = r * gain
            } else {
                outLeft.pointer[frame * outLeft.stride] = (l + r) * 0.5 * gain
            }
        }
        current = goal
        peak.pointee = loudest
    }

    private struct Samples {
        var pointer: UnsafeMutablePointer<Float>
        var stride: Int
        var frames: Int
    }

    private func samples(_ list: UnsafeMutableAudioBufferListPointer, _ channel: Channel) -> Samples? {
        guard channel.buffer < list.count else { return nil }
        let buffer = list[channel.buffer]
        guard let data = buffer.mData, buffer.mNumberChannels > 0 else { return nil }
        let stride = Int(buffer.mNumberChannels)
        guard channel.offset < stride else { return nil }
        let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / stride
        return Samples(pointer: data.assumingMemoryBound(to: Float.self) + channel.offset, stride: stride, frames: frames)
    }
}
