// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Otowake",
    // アプリごとの音を取り出す仕組み（プロセスタップ）は macOS 14.2 から
    platforms: [.macOS("14.2")],
    targets: [
        .target(name: "OtowakeCore"),
        // GitHub の Release からの更新と、iCloud Drive での設定の同期（app-common からの写し）
        .target(name: "AppCommon"),
        // メニューバーに常駐するアプリ本体
        .executableTarget(name: "Otowake", dependencies: ["OtowakeCore", "AppCommon"]),
        // 音を出しているプロセスや出力先の様子を調べるためのコマンド
        .executableTarget(name: "otowake-probe", dependencies: ["OtowakeCore"]),
        .testTarget(name: "OtowakeCoreTests", dependencies: ["OtowakeCore"]),
    ]
)
