import Foundation

/// アプリごとの音量の設定（保存するもの）
public struct AppVolumeSetting: Codable, Equatable, Sendable {
    /// Mac 全体の音量に対する割合（0〜1）。1 なら全体と同じ
    public var relative: Double
    /// 消音中か（解いたら relative に戻る）
    public var muted: Bool

    public init(relative: Double, muted: Bool = false) {
        self.relative = min(max(relative, 0), 1)
        self.muted = muted
    }

    /// 全体と同じ（＝何もしなくてよい）か
    public var isDefault: Bool { !muted && relative >= VolumeMath.syncThreshold }

    /// 音が出ない状態か（消音中、またはつまみがいちばん左）
    public var isSilent: Bool { muted || relative <= VolumeMath.silentThreshold }

    /// 消音ボタンを押したとき。音が出ない状態なら鳴らし、鳴っていれば消す。
    /// つまみをいちばん左にしてあったときは、鳴らすと「全体と同じ」に戻る
    public func toggledMute() -> AppVolumeSetting {
        if isSilent {
            return AppVolumeSetting(relative: relative <= VolumeMath.silentThreshold ? 1 : relative, muted: false)
        }
        return AppVolumeSetting(relative: relative, muted: true)
    }
}

/// アプリの音に対してすること
public enum TapAction: Equatable, Sendable {
    /// 何もしない（元のまま鳴らす）
    case none
    /// 消す
    case mute
    /// この倍率で流し直す（0〜1）
    case gain(Float)
}

/// 音量の考え方。
///
/// Windows の「音量ミキサー」と同じく、アプリの音量は Mac 全体の音量を上限とする。
/// - アプリのつまみの位置 ＝ 全体の音量 × 割合。何も設定していないアプリは割合 1 なので、全体のつまみと一緒に動く
/// - アプリのつまみを全体より上へ動かすと、全体の音量もそこまで上がる（そのアプリは「全体と同じ」に戻る）
/// - 鳴らす大きさは「Mac 全体の音量をそのつまみの位置まで下げたときと同じ」にする
public enum VolumeMath {
    /// 割合がこれ以上なら「全体と同じ」とみなす
    public static let syncThreshold = 0.995
    /// 割合がこれ以下なら「音が出ない」とみなす
    public static let silentThreshold = 0.001

    /// アプリのつまみの位置（0〜1）
    public static func displayLevel(master: Double, setting: AppVolumeSetting?) -> Double {
        guard let setting else { return master }
        return setting.muted ? 0 : master * setting.relative
    }

    public struct DragResult: Equatable {
        /// 新しい設定。nil なら「全体と同じ」に戻す
        public var setting: AppVolumeSetting?
        /// 全体の音量も変えるときの値
        public var master: Double?
    }

    /// アプリのつまみを level まで動かしたとき
    /// - Parameter canRaiseMaster: 全体の音量を変えられる出力先か
    public static func drag(to level: Double, master: Double, canRaiseMaster: Bool) -> DragResult {
        let level = min(max(level, 0), 1)
        if canRaiseMaster, level > master + 0.001 {
            return DragResult(setting: nil, master: level)
        }
        let relative = master > 0.0001 ? min(level / master, 1) : (level > 0 ? 1 : 0)
        let setting = AppVolumeSetting(relative: relative)
        return DragResult(setting: setting.isDefault ? nil : setting, master: nil)
    }

    /// 音に対してすること
    public static func action(master: Double, setting: AppVolumeSetting?, curve: VolumeCurve) -> TapAction {
        guard let setting, !setting.isDefault else { return .none }
        if setting.isSilent { return .mute }
        // 全体の音量が 0 のときは何も聞こえないので、倍率はどれでもよい
        guard master > 0.0001 else { return .gain(Float(setting.relative * setting.relative)) }
        let full = curve.amplitude(at: master)
        guard full > 0 else { return .gain(Float(setting.relative)) }
        let gain = curve.amplitude(at: master * setting.relative) / full
        return .gain(Float(min(max(gain, 0), 1)))
    }
}
