// swift-tools-version: 6.1
import Foundation
import PackageDescription

/// 内置浏览器的 Chromium 内核(CEF):tools/fetch-cef.sh 取到仓库外的共享缓存,WAI_CEF_ROOT 可覆盖。
/// 没取过时 CEFBridge 与 wai-cef-helper 编成桩,应用照常编译,只是浏览器面板提示没有内核。
let cefRoot = ProcessInfo.processInfo.environment["WAI_CEF_ROOT"]
    ?? FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Caches/Waisland/cef/current"
let cefWrapperDir = cefRoot + "/build/libcef_dll_wrapper"
let hasCEF = FileManager.default.fileExists(atPath: cefRoot + "/include/cef_app.h")
    && FileManager.default.fileExists(atPath: cefWrapperDir + "/libcef_dll_wrapper.a")
// 与 libcef_dll_wrapper 的编译参数对齐:不开 RTTI 与 C++ 异常,定义 CEF_USE_SANDBOX
let cefCxx: [CXXSetting] = hasCEF
    ? [.unsafeFlags(["-I\(cefRoot)", "-fno-rtti", "-fno-exceptions", "-DCEF_USE_SANDBOX"])] : []
let cefLink: [LinkerSetting] = hasCEF ? [.unsafeFlags(["-L\(cefWrapperDir)", "-lcef_dll_wrapper"])] : []

/// 链接时声明按 macOS 26.5 SDK 构建。系统按二进制里记的 SDK 版本决定给新版还是旧版界面
/// (红绿灯大小与间距、绿灯悬停的「移动与调整大小」菜单等);SwiftPM 的构建系统会把它记成
/// 部署目标 14.0,应用就一直拿旧版界面。最低支持系统仍是 macOS 14。
let sdkVersion: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "14.0", "-Xlinker", "26.5"]),
]

let package = Package(
    name: "Waisland",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.4", traits: []),
        .package(path: "app-ios/WaiMobileCore"),
    ],
    targets: [
        .executableTarget(
            name: "Waisland",
            dependencies: [
                "CEFBridge",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "WaiMobileCore", package: "WaiMobileCore"),
            ],
            path: "app-desktop/Waisland",
            linkerSettings: sdkVersion
        ),
        // 内置浏览器的 CEF 桥接(ObjC++),给 Swift 的接口在 include/WAICEF.h
        .target(
            name: "CEFBridge",
            path: "app-desktop/CEFBridge",
            cxxSettings: cefCxx,
            linkerSettings: cefLink + [.linkedFramework("AppKit")]
        ),
        // Chromium 子进程,build-app.sh 复制成 Contents/Frameworks/WAI Helper*.app
        .executableTarget(
            name: "wai-cef-helper",
            path: "app-desktop/CEFHelper",
            cxxSettings: cefCxx,
            linkerSettings: cefLink + sdkVersion
        ),
        // 外部智能体 hook 的上报程序,随包放进 Contents/Helpers/
        .executableTarget(
            name: "wai-hook",
            path: "app-desktop/WaiHook",
            linkerSettings: sdkVersion
        ),
        .testTarget(
            name: "WaislandTests",
            dependencies: [
                "Waisland",
                .product(name: "WaiMobileCore", package: "WaiMobileCore"),
            ],
            path: "Tests/WaislandTests",
            // 会话索引的合成样本按路径读取,不作为源文件或资源参与构建
            exclude: ["Fixtures"]
        )
    ],
    // Relaxed concurrency for the UI skeleton; tighten to .v6 once the kernel lands.
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx20
)
