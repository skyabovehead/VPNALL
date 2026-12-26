// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VPNALL",
    platforms: [.macOS(.v14)],
    targets: [
        // Без UI и без root: команды, протокол моста, разбор status.
        .target(name: "GuardCore"),
        // Посредник, который входит на прокси владельца. Работает в приложении, без root.
        .target(name: "ProxyRelay", dependencies: ["GuardCore"]),
        // Состояние экрана и SwiftUI.
        .target(name: "GuardUI", dependencies: ["GuardCore", "ProxyRelay"]),
        // Логика root-моста. Отдельно от UI, чтобы в процесс root не попадал AppKit.
        .target(name: "BridgeCore", dependencies: ["GuardCore"]),
        .executableTarget(name: "VPNALL", dependencies: ["GuardUI"]),
        .executableTarget(name: "vpnall-bridge", dependencies: ["BridgeCore"]),
        .testTarget(name: "GuardCoreTests", dependencies: ["GuardCore"], resources: [.copy("Fixtures")]),
        .testTarget(name: "ProxyRelayTests", dependencies: ["ProxyRelay"]),
        .testTarget(name: "GuardUITests", dependencies: ["GuardUI"]),
        // Мост без root отдельным процессом: в тестах его убивают посреди команды. В приложение не входит.
        .executableTarget(name: "bridge-test-host", dependencies: ["BridgeCore"], path: "Tests/BridgeTestHost"),
        .testTarget(name: "BridgeCoreTests", dependencies: ["BridgeCore", "bridge-test-host"], resources: [.copy("Helpers")]),
    ]
)
