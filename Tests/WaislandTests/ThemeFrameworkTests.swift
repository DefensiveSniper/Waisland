import AppKit
import XCTest
@testable import Waisland

@MainActor
final class ThemeFrameworkTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        suiteName = "ThemeFrameworkTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wai-theme-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func repoThemesRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("app-desktop/Resources/Themes", isDirectory: true)
    }

    func testSlotLevelRoundTripsAsManifestData() throws {
        for level in ["off", "subtle", "full"] {
            let data = Data(#"{"kind":"image","level":"\#(level)"}"#.utf8)
            let slot = try JSONDecoder().decode(ThemeSlotSpec.self, from: data)
            XCTAssertEqual(slot.level?.rawValue, level)
            let encoded = try JSONEncoder().encode(slot)
            XCTAssertEqual(try JSONDecoder().decode(ThemeSlotSpec.self, from: encoded), slot)
        }
    }

    func testBuiltInChristmasSleighManifestDecodesAndLoadsAssets() throws {
        let bundled = repoThemesRoot()
        let userDir = tempRoot.appendingPathComponent("user-empty", isDirectory: true)
        let store = ThemeStore(
            defaults: defaults,
            bundledRoot: bundled,
            userRoot: userDir,
            environment: [:],
            watchUserDirectory: false
        )

        XCTAssertEqual(store.active.id, ResolvedTheme.defaultID)
        XCTAssertTrue(store.active.slots.isEmpty)
        XCTAssertTrue(store.available.contains { $0.id == "christmas-sleigh" })

        store.select("christmas-sleigh")
        let theme = store.active
        XCTAssertEqual(theme.id, "christmas-sleigh")
        XCTAssertEqual(theme.name, "圣诞")
        XCTAssertFalse(theme.isDefault)
        XCTAssertNotNil(theme.aboutIconURL)
        XCTAssertNotNil(store.aboutIconImage(for: "christmas-sleigh"))
        XCTAssertEqual(theme.copy.islandIdleGreeting, "Merry WAI")
        XCTAssertEqual(theme.copy.homeHeaderBadge, "✦ 圣诞")
        XCTAssertEqual(theme.sprites?.minDisplaySize, 17)
        XCTAssertEqual(theme.sprites?.standCells.isEmpty, false)
        XCTAssertEqual(theme.sprites?.eyeSparkleCells.isEmpty, false)

        // 验证全部 35 个视觉槽位（brand.sounds 为可选扩展槽）均已配置且所有引用贴图资产落盘可达。
        let visualSlots = ThemeSlotID.allCases.filter { $0 != .brandSounds }
        XCTAssertEqual(visualSlots.count, 35)
        for slotID in visualSlots {
            let spec = try XCTUnwrap(theme.slot(slotID), "缺少槽位配置: \(slotID.rawValue)")
            let specs = [spec] + (spec.layers ?? [])
            for entry in specs {
                if let rel = entry.asset {
                    XCTAssertNotNil(
                        theme.assetURL(relativePath: rel),
                        "槽位 \(slotID.rawValue) 资产不存在: \(rel)"
                    )
                }
            }
        }

        // 验证新增 5 张 2x 透明 PNG 资产均可安全解析。
        for rel in [
            "assets/sidebar-tree.png",
            "assets/pine-sprig.png",
            "assets/dispatch-charm.png",
            "assets/backdrop-dots.png",
            "assets/viewer-filigree.png",
        ] {
            XCTAssertNotNil(theme.assetURL(relativePath: rel), "缺少资产: \(rel)")
        }

        // 验证核心雪景粒子数量与堆积上限字段。
        let snow = try XCTUnwrap(theme.slot(.chatSideMargins))
        XCTAssertEqual(snow.kind, .particles)
        XCTAssertEqual(snow.clampedParticleCount, 52)
        XCTAssertEqual(snow.accumulation?.clampedBottomHeight, 22)
        XCTAssertEqual(snow.accumulation?.clampedBackHeight, 28)
        XCTAssertEqual(snow.accumulation?.clampedLedgeHeight, 14)
    }

    func testForwardCompatibilityIgnoresUnknownSlotsKindsAndFields() throws {
        let json = """
        {
          "schemaVersion": 99,
          "id": "future-theme",
          "name": "未来主题",
          "futureTopLevelField": { "nested": [1, 2, 3] },
          "tokens": {
            "accent": "#FFB81C",
            "unknownToken": "#123456"
          },
          "slots": {
            "future.unknownSlot": {
              "kind": "image",
              "asset": "assets/future.png"
            },
            "chat.headerGarland": {
              "kind": "hologramShader3D",
              "opacity": 0.9
            },
            "composer.shell": {
              "kind": "borderGlow",
              "lineWidth": 1.5,
              "futureSlotProp": true
            }
          }
        }
        """
        let manifest = try JSONDecoder().decode(ThemeManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.id, "future-theme")
        XCTAssertNil(manifest.slots?["chat.headerGarland"], "未知原语 kind 应被静默过滤")
        XCTAssertNotNil(manifest.slots?["future.unknownSlot"], "未知 slotId 保留在字典中不报错")
        XCTAssertEqual(manifest.slots?["composer.shell"]?.kind, .borderGlow)
    }

    func testMalformedPackSkippedAndInvalidActiveFallsBackToDefault() throws {
        let userDir = tempRoot.appendingPathComponent("user", isDirectory: true)
        let brokenDir = userDir.appendingPathComponent("broken-pack", isDirectory: true)
        let goodDir = userDir.appendingPathComponent("good-pack", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: goodDir, withIntermediateDirectories: true)

        try Data("{ invalid json".utf8).write(to: brokenDir.appendingPathComponent("theme.json"))
        try Data(#"{"id":"good-pack","name":"有效包"}"#.utf8)
            .write(to: goodDir.appendingPathComponent("theme.json"))

        defaults.set("non-existent-id", forKey: SettingsKeys.themeID)
        let store = ThemeStore(
            defaults: defaults,
            bundledRoot: nil,
            userRoot: userDir,
            environment: [:],
            watchUserDirectory: false
        )

        XCTAssertEqual(store.active.id, ResolvedTheme.defaultID)
        XCTAssertFalse(store.available.contains { $0.id == "broken-pack" })
        XCTAssertTrue(store.available.contains { $0.id == "good-pack" })
    }

    func testPathTraversalAssetsAreRejected() throws {
        let packDir = tempRoot.appendingPathComponent("safe-pack", isDirectory: true)
        let assetsDir = packDir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

        let secret = tempRoot.appendingPathComponent("outside.png")
        let valid = assetsDir.appendingPathComponent("ok.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: secret)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: valid)

        XCTAssertNil(ResolvedTheme.safeAssetURL(relativePath: "../outside.png", in: packDir))
        XCTAssertNil(ResolvedTheme.safeAssetURL(relativePath: "/etc/hosts", in: packDir))
        XCTAssertNil(ResolvedTheme.safeAssetURL(relativePath: "assets/../../outside.png", in: packDir))
        XCTAssertEqual(
            ResolvedTheme.safeAssetURL(relativePath: "assets/ok.png", in: packDir)?.lastPathComponent,
            "ok.png"
        )
    }

    func testUserPackOverridesBuiltInPackWithSameID() throws {
        let bundled = tempRoot.appendingPathComponent("bundled", isDirectory: true)
        let user = tempRoot.appendingPathComponent("user", isDirectory: true)
        let bPack = bundled.appendingPathComponent("christmas-sleigh", isDirectory: true)
        let uPack = user.appendingPathComponent("christmas-sleigh", isDirectory: true)
        try FileManager.default.createDirectory(at: bPack, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: uPack, withIntermediateDirectories: true)

        try Data(##"{"id":"christmas-sleigh","name":"内置版","tokens":{"accent":"#FFB81C"}}"##.utf8)
            .write(to: bPack.appendingPathComponent("theme.json"))
        try Data(##"{"id":"christmas-sleigh","name":"用户定制版","tokens":{"accent":"#00A651"}}"##.utf8)
            .write(to: uPack.appendingPathComponent("theme.json"))

        let store = ThemeStore(
            defaults: defaults,
            bundledRoot: bundled,
            userRoot: user,
            environment: [:],
            watchUserDirectory: false
        )
        store.select("christmas-sleigh")

        XCTAssertEqual(store.active.name, "用户定制版")
        XCTAssertFalse(store.active.isBuiltIn)
        XCTAssertEqual(store.active.tokens.accent, ThemeColor(hex: "#00A651"))
    }

    func testEnvOverrideDoesNotPolluteUserDefaults() {
        let bundled = repoThemesRoot()
        defaults.set("default", forKey: SettingsKeys.themeID)

        let store = ThemeStore(
            defaults: defaults,
            bundledRoot: bundled,
            userRoot: tempRoot.appendingPathComponent("empty", isDirectory: true),
            environment: ["WAI_THEME": "christmas-sleigh"],
            watchUserDirectory: false
        )

        XCTAssertEqual(store.active.id, "christmas-sleigh")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.themeID), "default")

        // 存在 WAI_THEME 覆盖时调用 select 也不应污染持久化的 UserDefaults。
        store.select("default")
        XCTAssertEqual(store.active.id, "default")
        XCTAssertEqual(defaults.string(forKey: SettingsKeys.themeID), "default")
    }

    func testSlotRegistryCoversAll36SlotsAndAccumulationClamps() {
        XCTAssertEqual(ThemeSlotID.allCases.count, 36)
        XCTAssertEqual(ThemeSlotSpec.maxParticleCount, 64)
        let accum = ThemeAccumulationSpec(
            bottomFloor: .init(enabled: true, maxHeight: 99, backMaxHeight: 120, crestColor: nil, baseColor: nil, backColor: nil),
            surfaceLedges: ["composer.top"],
            ledgeMaxHeight: 80,
            ledgeMaxLip: 25
        )
        XCTAssertEqual(accum.clampedBottomHeight, 28)
        XCTAssertEqual(accum.clampedBackHeight, 28)
        XCTAssertEqual(accum.clampedLedgeHeight, 14)
        XCTAssertEqual(accum.clampedLedgeLip, 6)
    }

    func testTaskDockSheenIsIndependentPerCard() throws {
        let first = TaskDockChrome()
        let second = TaskDockChrome()
        let layer = CALayer()
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 76)
        first.install(on: layer)
        second.install(on: CALayer())
        first.layout(in: bounds)
        first.restartSheen(in: bounds)
        let host = try XCTUnwrap(layer.sublayers?.first)
        XCTAssertEqual(host.frame, bounds)
        XCTAssertEqual(host.sublayers?.map { $0.frame.width }, [180, 140])
        XCTAssertTrue(first.isSheenAnimating)
        XCTAssertFalse(second.isSheenAnimating)
        second.restartSheen(in: bounds)
        first.stopSheen()
        XCTAssertFalse(first.isSheenAnimating)
        XCTAssertTrue(second.isSheenAnimating)
        second.stopSheen()
    }

    func testAmbientBurstStartsHiddenOnColdLaunch() {
        let bundled = repoThemesRoot()
        defaults.set("christmas-sleigh", forKey: SettingsKeys.themeID)
        let store = ThemeStore(
            defaults: defaults,
            bundledRoot: bundled,
            userRoot: tempRoot.appendingPathComponent("empty", isDirectory: true),
            environment: [:],
            watchUserDirectory: false
        )
        XCTAssertEqual(store.active.id, "christmas-sleigh")

        let burst = ThemeAmbientBurstNSView(store: store)
        XCTAssertTrue(burst.isHidden)
        XCTAssertNil(burst.hitTest(.zero))
    }
}
