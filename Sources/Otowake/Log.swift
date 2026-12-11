import Foundation

/// 動きの記録（~/Library/Logs/Otowake/otowake.log）。音を変えたあとで、何が起きたかを確かめるために残す
enum Log {
    static let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Otowake/otowake.log")

    private static let queue = DispatchQueue(label: "technology.ansung.Otowake.log")
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func write(_ text: String) {
        let now = Date()
        queue.async {
            let line = Data((formatter.string(from: now) + " " + text + "\n").utf8)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url)
            }
        }
    }

    /// 書き終わるまで待つ（終了の直前に呼ぶ）
    static func flush() {
        queue.sync {}
    }
}
