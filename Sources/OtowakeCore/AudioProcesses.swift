import CoreAudio
import Darwin
import Foundation

/// Core Audio から見た「音を扱っているプロセス」1つ
public struct AudioProcess: Equatable, Sendable {
    public let objectID: AudioObjectID
    public let pid: pid_t
    public let bundleID: String?
    /// いま音を出しているか
    public let isRunningOutput: Bool
    /// 実行ファイルの場所
    public let path: String?

    public var executableName: String {
        path.map { ($0 as NSString).lastPathComponent } ?? bundleID ?? "PID \(pid)"
    }
}

public enum AudioProcessCatalog {
    /// 音を扱っているプロセスの一覧（Core Audio の「プロセスオブジェクト」）
    public static func all() -> [AudioProcess] {
        let ids = CA.getArray(CA.system, CA.address(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)
        return ids.compactMap(process)
    }

    public static func process(_ id: AudioObjectID) -> AudioProcess? {
        guard let pid = CA.get(id, CA.address(kAudioProcessPropertyPID), as: pid_t.self), pid > 0 else { return nil }
        let bundleID = CA.getString(id, CA.address(kAudioProcessPropertyBundleID)).flatMap { $0.isEmpty ? nil : $0 }
        let output = CA.get(id, CA.address(kAudioProcessPropertyIsRunningOutput), as: UInt32.self) ?? 0
        return AudioProcess(objectID: id, pid: pid, bundleID: bundleID, isRunningOutput: output != 0, path: ProcessTools.path(of: pid))
    }
}

/// プロセスの親子・持ち主を調べる道具
public enum ProcessTools {
    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t

    /// macOS が「このプロセスの持ち主」とみなしているプロセス。
    /// Safari の音は WebKit の別プロセスが出すが、その持ち主は Safari になる。
    /// 公開されていない関数なので、見つからなければ nil を返す
    private static let responsibleFunction: ResponsibleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    public static var canFindResponsibleProcess: Bool { responsibleFunction != nil }

    public static func responsiblePID(of pid: pid_t) -> pid_t? {
        guard let function = responsibleFunction else { return nil }
        let result = function(pid)
        return result > 0 ? result : nil
    }

    public static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let parent = pid_t(info.pbi_ppid)
        return parent > 1 ? parent : nil
    }

    public static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 音を出しているプロセスが、どのアプリのものかを決める。
    /// `apps` は「アプリの PID → アプリ（.app）の場所」。見つからなければ nil
    public static func owner(of pid: pid_t, path: String?, apps: [pid_t: String]) -> pid_t? {
        if apps[pid] != nil { return pid }
        if let responsible = responsiblePID(of: pid), apps[responsible] != nil { return responsible }
        var current = pid
        for _ in 0..<32 {
            guard let parent = parentPID(of: current) else { break }
            if apps[parent] != nil { return parent }
            current = parent
        }
        if let path {
            // アプリの中に入っている補助プログラム（Chrome の Helper など）
            let match = apps
                .filter { path.hasPrefix($0.value.hasSuffix("/") ? $0.value : $0.value + "/") }
                .max { $0.value.count < $1.value.count }
            if let match { return match.key }
        }
        return nil
    }
}
