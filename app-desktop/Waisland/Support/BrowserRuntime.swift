import CEFBridge
import Foundation
import Security

/// 内置浏览器的 Chromium 内核(CEF):框架在 main 最开头装进进程,第一次打开网页标签时才起,应用退出前关掉。
///
/// 登录态跨启动保留:资料在 ~/.wai/browser,cookie 由 Chromium 用钥匙串里的一把密钥加密。
/// 自签名证书下钥匙串条目的授权钉在写入那一刻的二进制上,重新打包后 Chromium 去读会弹「输入登录密码」,
/// 读不到 cookie 就全丢。所以这把密钥另存一份在 WAI 自己的钥匙串条目里(KeychainStore,启动时本来就解锁),
/// 每次起内核前用当前构建把 Chromium 的那一项删掉重建:不弹框,登录也不丢(tools/cef-spike 实测)。
@MainActor
enum BrowserRuntime {
    /// 上次起内核失败的原因;面板上显示,不反复重试。
    private(set) static var startError: String?
    private(set) static var isShuttingDown = false

    /// 离屏出图另给了临时资料目录(WAI_SNAPSHOT_BROWSER + WAI_BROWSER_ROOT):照常起内核,不碰钥匙串
    static var isSnapshotBrowser: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["WAI_SNAPSHOT_BROWSER"] != nil && env["WAI_BROWSER_ROOT"] != nil
    }

    /// 离屏出图、无头自检等模式不起内核:它们和正在运行的 WAI 共用资料目录,会抢锁。
    static var isEnabled: Bool {
        if isSnapshotBrowser { return true }
        let env = ProcessInfo.processInfo.environment
        return !KeychainStore.bypass
            && ["WAI_SNAPSHOT_DIR", "WAI_RENDER_DIR", "WAI_PERF", "WAI_SELFCHECK", "WAI_APPSERVER_TEST",
                "WAI_EVOLVE_SERVER_TEST", "WAI_NO_KEYCHAIN"].allSatisfy { env[$0] == nil }
    }

    /// 把内核框架装进进程(约 20ms),main.swift 第一件事就调。框架会替换整个进程的内存分配器,
    /// 等别的线程跑起来再装,正在分配或释放内存的线程会崩。
    static func loadFramework() {
        if isEnabled { WAICEFRuntime.loadFramework() }
    }

    /// 内核在跑就返回 true;没起就起。失败时 startError 写原因。
    static func ensureStarted() -> Bool {
        if isShuttingDown { return false }
        if WAICEFRuntime.isRunning { return true }
        if startError != nil { return false }
        guard isEnabled else {
            startError = "这个模式下不启动浏览器内核"
            return false
        }
        guard WAICEFRuntime.isAvailable else {
            startError = "这个安装包里没有浏览器内核"
            return false
        }
        let root = AppPaths.browserProfileRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if !isSnapshotBrowser { prepareSafeStorage(profile: root) }

        let config = WAICEFRuntimeConfig()
        config.rootCachePath = root.path
        config.keychainService = safeStorageService
        config.keychainAccount = safeStorageAccount
        config.locale = "zh-CN"
        var error: NSString?
        if WAICEFRuntime.start(with: config, error: &error) { return true }
        startError = (error as String?) ?? "浏览器内核启动失败"
        return false
    }

    /// 应用退出前调:关掉所有网页标签再关内核,最多等 deadline 秒。
    static func shutdown(deadline: TimeInterval = 3, completion: @escaping @MainActor @Sendable () -> Void) {
        isShuttingDown = true
        WAICEFRuntime.shutdown(withDeadline: deadline) {
            MainActor.assumeIsolated { completion() }
        }
    }

    // MARK: cookie 加密密钥

    /// Chromium 存密钥的钥匙串条目。用自己的名字,不碰本机别的 Chromium 应用的「Chromium Safe Storage」。
    private static let safeStorageService = "WAI Safe Storage (\(Bundle.main.bundleIdentifier ?? "com.example.waisland"))"
    private static let safeStorageAccount = "WAI"
    /// 同一把密钥在 WAI 自己钥匙串条目里的位置。
    private static let vaultAccount = "browser.safeStorage"

    private static func prepareSafeStorage(profile: URL) {
        let marker = profile.appendingPathComponent(".safe-storage-seeded")
        if let key = KeychainStore.get(account: vaultAccount) {
            reseed(key)   // 把 Chromium 那一项的授权重钉到这版构建
            return
        }
        // 没读到密钥:只有资料目录还是空的(第一次用)才新建。否则可能是这次钥匙串没解锁,
        // 不能换新密钥,不然以前的登录全部作废;交给 Chromium 自己读(重打包后会弹一次框)。
        let fm = FileManager.default
        guard !fm.fileExists(atPath: marker.path),
              !fm.fileExists(atPath: profile.appendingPathComponent("Local State").path) else { return }
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return }
        let key = Data(bytes).base64EncodedString()
        // 存不进 WAI 的条目就不预置,让 Chromium 自己建(之后重打包会弹框,但登录照样保留)
        guard KeychainStore.set(key, account: vaultAccount), reseed(key) else { return }
        fm.createFile(atPath: marker.path, contents: nil)
    }

    /// 删掉重建 Chromium 的那一项:删除不需要授权,新建的条目归当前构建,Chromium 读它不弹框。
    @discardableResult
    private static func reseed(_ key: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: safeStorageService,
                                   kSecAttrAccount as String: safeStorageAccount]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(key.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
