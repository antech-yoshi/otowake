import AudioToolbox
import CoreAudio
import Foundation

/// Mac 全体の音量（メニューバーやキーボードの音量キーで変わるもの）
public enum SystemVolume {
    public struct State: Equatable, Sendable {
        /// 0〜1
        public var level: Double
        public var muted: Bool

        public init(level: Double, muted: Bool) {
            self.level = level
            self.muted = muted
        }
    }

    static let volumeAddress = CA.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    static let muteAddress = CA.address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)

    /// 音量を持たない出力先（HDMI のモニターなど）では nil
    public static func read(_ device: OutputDevice) -> State? {
        guard CA.has(device.id, volumeAddress),
              let level = CA.get(device.id, volumeAddress, as: Float32.self) else { return nil }
        let muted = CA.has(device.id, muteAddress) ? (CA.get(device.id, muteAddress, as: UInt32.self) ?? 0) != 0 : false
        return State(level: Double(min(max(level, 0), 1)), muted: muted)
    }

    public static func canSet(_ device: OutputDevice) -> Bool {
        CA.has(device.id, volumeAddress) && CA.isSettable(device.id, volumeAddress)
    }

    public static func set(_ device: OutputDevice, level: Double) {
        CA.set(device.id, volumeAddress, Float32(min(max(level, 0), 1)))
        // 消音中に音量を上げたら、消音も解く（メニューバーの音量と同じふるまい）
        if level > 0, CA.has(device.id, muteAddress), CA.isSettable(device.id, muteAddress),
           (CA.get(device.id, muteAddress, as: UInt32.self) ?? 0) != 0 {
            CA.set(device.id, muteAddress, UInt32(0))
        }
    }

    public static func setMuted(_ device: OutputDevice, _ muted: Bool) {
        guard CA.has(device.id, muteAddress), CA.isSettable(device.id, muteAddress) else { return }
        CA.set(device.id, muteAddress, UInt32(muted ? 1 : 0))
    }

    /// 音量・消音が変わったときに呼ばれるようにする。戻り値を捨てると見張りをやめる
    public static func observe(_ device: OutputDevice, queue: DispatchQueue, _ handler: @escaping () -> Void) -> AnyObject {
        let watcher = PropertyWatcher(queue: queue)
        watcher.watch(device.id, volumeAddress, handler)
        watcher.watch(device.id, muteAddress, handler)
        return watcher
    }
}

/// 音量の目盛り（0〜1）と、実際の音の大きさ（dB）の対応。
/// アプリの音量を「Mac 全体の音量をそこまで下げたときと同じ大きさ」にするのに使う
public struct VolumeCurve: Sendable {
    /// 0, 0.01, …, 1 のときの dB
    private let table: [Double]
    /// 出力先の機器から目盛りを読めたか（読めなければ目安の式を使う）
    public let isFromDevice: Bool

    public init(device: OutputDevice?) {
        if let device, let table = Self.readTable(device) {
            self.table = table
            isFromDevice = true
        } else {
            table = (0...100).map { Self.fallbackDecibels(Double($0) / 100) }
            isFromDevice = false
        }
    }

    /// 目盛りを直接渡す（テスト用）
    public init(table: [Double]) {
        precondition(table.count >= 2)
        self.table = table
        isFromDevice = true
    }

    /// 目盛り → dB。0 のときは -∞
    public func decibels(at scalar: Double) -> Double {
        let scalar = min(max(scalar, 0), 1)
        if scalar <= 0 { return -.infinity }
        let position = scalar * Double(table.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, table.count - 1)
        let fraction = position - Double(lower)
        let a = table[lower], b = table[upper]
        if !a.isFinite { return fraction > 0 ? b + 20 * log10(fraction) : a }
        return a + (b - a) * fraction
    }

    /// 目盛り → 音の大きさ（振幅の倍率。1 が最大）
    public func amplitude(at scalar: Double) -> Double {
        let db = decibels(at: scalar)
        let top = decibels(at: 1)
        guard db.isFinite, top.isFinite else { return 0 }
        return pow(10, (db - top) / 20)
    }

    /// 機器の目盛りが読めないときの目安（およそ 2 乗の曲線）
    static func fallbackDecibels(_ scalar: Double) -> Double {
        scalar <= 0 ? -.infinity : 40 * log10(scalar)
    }

    private static func readTable(_ device: OutputDevice) -> [Double]? {
        // 全体の音量を持つ機器はチャンネル 0、左右別々の機器はチャンネル 1 の目盛りを使う
        for element in [kAudioObjectPropertyElementMain, 1] {
            let address = CA.address(kAudioDevicePropertyVolumeScalarToDecibels, kAudioDevicePropertyScopeOutput, element)
            guard CA.has(device.id, address) else { continue }
            var values: [Double] = []
            for step in 0...100 {
                guard let db = translate(device.id, address, Float32(Double(step) / 100)) else { values = []; break }
                values.append(Double(db))
            }
            guard values.count == 101, let first = values.first, let last = values.last, last > first else { continue }
            // 0 のときは無音として扱う
            values[0] = -.infinity
            return values
        }
        return nil
    }

    /// 目盛りを入れて呼ぶと、同じ場所に dB が入って返ってくる
    private static func translate(_ device: AudioObjectID, _ address: AudioObjectPropertyAddress, _ scalar: Float32) -> Float32? {
        var address = address
        var value = scalar
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        return status == noErr && value.isFinite ? value : nil
    }
}

/// Core Audio のプロパティの変化を見張る。解放すると見張りをやめる
public final class PropertyWatcher {
    private let queue: DispatchQueue
    private var entries: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    public init(queue: DispatchQueue) {
        self.queue = queue
    }

    public func watch(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ handler: @escaping () -> Void) {
        guard CA.has(object, address) else { return }
        var address = address
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        if AudioObjectAddPropertyListenerBlock(object, &address, queue, block) == noErr {
            entries.append((object, address, block))
        }
    }

    deinit {
        for (object, address, block) in entries {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        }
    }
}
