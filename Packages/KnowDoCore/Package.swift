// swift-tools-version:5.9
// KnowDoCore：知行各苹果端共用的纯逻辑（数据模型、未知字段保全、四铁律合并、云端行转换、计时计算）。
// 不依赖 AppKit / SwiftUI，可在 Linux 上 swift build / swift test。
import PackageDescription

let package = Package(
    name: "KnowDoCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "KnowDoCore", targets: ["KnowDoCore"]),
    ],
    targets: [
        .target(name: "KnowDoCore"),
        .testTarget(name: "KnowDoCoreTests", dependencies: ["KnowDoCore"]),
    ]
)
