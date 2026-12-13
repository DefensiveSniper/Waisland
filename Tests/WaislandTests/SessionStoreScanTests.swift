import XCTest
@testable import Waisland

/// 锁定会话头部扫描的语义:分块逐行解析必须与「一次性读满 256KB 再 split」等价。
final class SessionStoreScanTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wai-scan-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func write(_ name: String, _ lines: [String]) {
        let url = dir.appendingPathComponent(name)
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func meta(_ id: String, _ originator: String,
                      at ts: String = "2026-08-07T10:00:00.000Z") -> String {
        #"{"type":"session_meta","payload":{"id":"\#(id)","originator":"\#(originator)","timestamp":"\#(ts)"}}"#
    }
    private let turn = #"{"type":"turn_context","payload":{"model":"claude-opus-5"}}"#
    private func userMsg(_ text: String) -> String {
        #"{"type":"event_msg","payload":{"type":"user_message","message":"\#(text)"}}"#
    }

    func testParsesHeadFieldsFromFirstLines() {
        write("rollout-a.jsonl", [meta("s1", "wai-island"), turn, userMsg("打开音乐")])
        let list = SessionStore.list(roots: [dir], threadTitles: [:])
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, "s1")
        XCTAssertTrue(list[0].isFromIsland)
        XCTAssertEqual(list[0].model, "claude-opus-5")
        XCTAssertEqual(list[0].title, "打开音乐")
    }

    /// 末行没有换行符时也必须被解析(分块读的边界情况:EOF 前的残留缓冲)。
    func testLastLineWithoutTrailingNewline() {
        write("rollout-b.jsonl", [meta("s2", "wai_exec"), turn, userMsg("末行无换行")])
        let list = SessionStore.list(roots: [dir], threadTitles: [:])
        XCTAssertEqual(list.first?.title, "末行无换行")
        XCTAssertFalse(list.first?.isFromIsland ?? true)
    }

    /// 首条用户消息跨过 16KB 分块边界:必须继续读下一块,而不是丢标题。
    func testFieldsBeyondFirstChunkAreStillFound() {
        let filler = (0..<40).map { #"{"type":"event_msg","payload":{"type":"noise","n":\#($0),"pad":"\#(String(repeating: "x", count: 800))"}}"# }
        write("rollout-c.jsonl", [meta("s3", "wai-island")] + filler + [turn, userMsg("跨块的标题")])
        let list = SessionStore.list(roots: [dir], threadTitles: [:])
        XCTAssertEqual(list.first?.model, "claude-opus-5")
        XCTAssertEqual(list.first?.title, "跨块的标题")
    }

    /// 没有 session_meta 的文件不是有效会话,必须整条丢弃。
    func testFileWithoutMetaIsSkipped() {
        write("rollout-d.jsonl", [turn, userMsg("孤儿")])
        XCTAssertTrue(SessionStore.list(roots: [dir], threadTitles: [:]).isEmpty)
    }

    /// 分叉会话的 rollout 首行之后还抄着父会话的 session_meta:深读不能让它盖掉自己的 id
    /// (曾导致设置 ▸ 会话翻到含分叉会话的那页时撞 id 崩溃)。
    func testForkedRolloutKeepsOwnIDWhenDeepParsed() {
        write("rollout-fork.jsonl", [meta("child", "wai-island"),
                                     meta("parent", "wai-island", at: "2026-08-06T10:00:00.000Z"),
                                     turn, userMsg("分叉后的消息")])
        let shallow = SessionStore.listMeta(roots: [dir], threadTitles: [:])
        XCTAssertEqual(shallow.map(\.id), ["child"])
        XCTAssertEqual(SessionStore.enrich(shallow[0], threadTitles: [:]).id, "child")
        XCTAssertEqual(SessionStore.list(roots: [dir], threadTitles: [:]).map(\.id), ["child"])
    }

    /// thread store 里的正式名覆盖首条消息预览。
    func testCanonicalTitleWins() {
        write("rollout-e.jsonl", [meta("s5", "wai-island"), turn, userMsg("首条消息")])
        let list = SessionStore.list(roots: [dir], threadTitles: ["s5": "我起的名字"])
        XCTAssertEqual(list.first?.title, "我起的名字")
    }

    /// 排序:最近活动在前。`lastActivityAt = max(meta 时间, 文件 mtime)`,故用未来时间戳
    /// 拉开差距(否则两份都被 mtime 之上的同一个 meta 时间打平,退化成按 id 倒序)。
    func testSortedByLastActivityDescending() {
        write("rollout-a.jsonl", [meta("aaa", "wai-island", at: "2027-01-01T00:00:00.000Z"),
                                  turn, userMsg("新")])
        write("rollout-b.jsonl", [meta("bbb", "wai-island", at: "2026-12-01T00:00:00.000Z"),
                                  turn, userMsg("旧")])
        let list = SessionStore.list(roots: [dir], threadTitles: [:])
        XCTAssertEqual(list.map(\.id), ["aaa", "bbb"])
    }

    // MARK: - 两阶段加载(浅扫排序分组 → 按页补齐)

    /// 浅扫只读首行 meta:排序与分组所需字段齐全,模型/标题预览留空。
    func testShallowScanHasMetaButNoPreview() {
        write("rollout-a.jsonl", [meta("s1", "wai-island"), turn, userMsg("打开音乐")])
        let list = SessionStore.listMeta(roots: [dir], threadTitles: [:])
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, "s1")
        XCTAssertTrue(list[0].isFromIsland)          // 分组可用
        XCTAssertFalse(list[0].enriched)
        XCTAssertTrue(list[0].model.isEmpty)         // 预览字段留给 enrich
        XCTAssertTrue(list[0].subtitle.isEmpty)
    }

    /// enrich 补齐模型与标题,结果与一次性深扫等价。
    func testEnrichMatchesDeepScan() {
        write("rollout-a.jsonl", [meta("s1", "wai-island"), turn, userMsg("打开音乐")])
        let shallow = SessionStore.listMeta(roots: [dir], threadTitles: [:])[0]
        let enriched = SessionStore.enrich(shallow, threadTitles: [:])
        let deep = SessionStore.list(roots: [dir], threadTitles: [:])[0]
        XCTAssertTrue(enriched.enriched)
        XCTAssertEqual(enriched.model, deep.model)
        XCTAssertEqual(enriched.title, deep.title)
        XCTAssertEqual(enriched.subtitle, deep.subtitle)
        XCTAssertEqual(enriched.id, deep.id)
    }

    /// 已补齐的原样返回,不重复读盘。
    func testEnrichIsIdempotent() {
        write("rollout-a.jsonl", [meta("s1", "wai-island"), turn, userMsg("打开音乐")])
        let deep = SessionStore.list(roots: [dir], threadTitles: [:])[0]
        XCTAssertEqual(SessionStore.enrich(deep, threadTitles: [:]), deep)
    }

    /// 浅扫的排序必须与深扫一致 —— 否则「先浅后补」会让行顺序在补齐时跳动。
    func testShallowAndDeepAgreeOnOrder() {
        write("rollout-a.jsonl", [meta("aaa", "wai-island", at: "2027-01-01T00:00:00.000Z"),
                                  turn, userMsg("新")])
        write("rollout-b.jsonl", [meta("bbb", "wai_exec", at: "2026-12-01T00:00:00.000Z"),
                                  turn, userMsg("旧")])
        XCTAssertEqual(SessionStore.listMeta(roots: [dir], threadTitles: [:]).map(\.id),
                       SessionStore.list(roots: [dir], threadTitles: [:]).map(\.id))
    }
}
