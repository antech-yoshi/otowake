import Foundation

/// 「画面収録とシステムオーディオ録音」のうち、システムオーディオ録音の許可。
/// アプリの音を横取りするのに要る。状態を調べる関数は公開されていないので、使えないときは unknown のまま
public enum AudioCapturePermission {
    public enum Status: Equatable, Sendable {
        case granted
        case denied
        case unknown
    }

    private typealias PreflightFunction = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFunction = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    /// 状態を調べる・確認を出す関数が使えるか
    public static var isAvailable: Bool {
        guard let handle else { return false }
        return dlsym(handle, "TCCAccessPreflight") != nil && dlsym(handle, "TCCAccessRequest") != nil
    }

    public static var status: Status {
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        let preflight = unsafeBitCast(symbol, to: PreflightFunction.self)
        switch preflight(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    /// まだ決まっていなければ、macOS の確認画面を出す
    public static func request(_ completion: @escaping (Bool) -> Void) {
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else {
            completion(false)
            return
        }
        let request = unsafeBitCast(symbol, to: RequestFunction.self)
        request(service, nil) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    /// システム設定の該当画面
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
}
