// swift-tools-version:5.9
// CEF 内嵌试验。两套宿主:
//   CEFSpike  最初的试验宿主(自带 SpikeBridge),drive.py 经 stdin 发原始 CDP
//   WAIHarness 对着 WAI 真正的源码跑:Sources/CEFBridge 链到 app-desktop/CEFBridge,
//              Sources/WAIHarness/BrowserDriver.swift 链到 app-desktop/Waisland/Model/BrowserDriver.swift
// 构建由 build.sh 驱动,它传入 CEF_ROOT(解压的发行包)与 CEF_WRAPPER(libcef_dll_wrapper.a 所在目录)。
import Foundation
import PackageDescription

let env = ProcessInfo.processInfo.environment
let cefRoot = env["CEF_ROOT"] ?? "/CEF_ROOT_NOT_SET"
let wrapperDir = env["CEF_WRAPPER"] ?? "/CEF_WRAPPER_NOT_SET"
// 与 libcef_dll_wrapper 的编译参数对齐:不开 RTTI 与 C++ 异常,定义 CEF_USE_SANDBOX
let cefFlags: [String] = ["-I\(cefRoot)", "-fno-rtti", "-fno-exceptions", "-DCEF_USE_SANDBOX"]
let wrapperLink: [LinkerSetting] = [.unsafeFlags(["-L\(wrapperDir)", "-lcef_dll_wrapper"])]

let package = Package(
    name: "CEFSpike",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "SpikeBridge",
            cxxSettings: [.unsafeFlags(cefFlags)],
            linkerSettings: wrapperLink + [.linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "CEFSpike",
            dependencies: ["SpikeBridge"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "CEFSpikeHelper",
            cxxSettings: [.unsafeFlags(cefFlags)],
            linkerSettings: wrapperLink
        ),
        .target(
            name: "CEFBridge",
            cxxSettings: [.unsafeFlags(cefFlags)],
            linkerSettings: wrapperLink + [.linkedFramework("AppKit")]
        ),
        .executableTarget(
            name: "WAIHarness",
            dependencies: ["CEFBridge"]
        ),
    ],
    cxxLanguageStandard: .cxx20
)
