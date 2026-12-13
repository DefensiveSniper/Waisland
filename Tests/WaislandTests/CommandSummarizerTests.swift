import XCTest
@testable import Waisland

/// 命令词提炼的回归:「运行 export/set/for」这类无信息标题的根治。
/// 断言经 stepSnapshot 端到端走(与实时展示同一条链),少数直击 CommandSummarizer。
final class CommandSummarizerTests: XCTestCase {

    private func title(_ cmd: String) -> String? {
        AppServerBridge.stepSnapshot(
            forItem: ["type": "commandExecution", "id": "c", "command": cmd],
            completed: true)?.title
    }

    func testSkipsExportChainToRealCommand() {
        XCTAssertEqual(title("export PATH=/opt/bin:$PATH && python3 tools/gen.py"),
                       "运行 python3…")
    }

    /// `set` 段里的选项名(pipefail)曾被当成真命令 → 标题「运行 pipefail」。
    func testSetOptionNameIsNotACommand() {
        XCTAssertEqual(title("set -euo pipefail\ncargo test -p wai-core"), "运行 cargo…")
        XCTAssertEqual(title(#"/bin/zsh -lc "set -euo pipefail; rg -n TODO src""#), "运行 rg…")
        XCTAssertEqual(title("set -o pipefail"), "执行命令…")
    }

    func testForLoopHeaderYieldsBodyCommand() {
        XCTAssertEqual(title("for f in *.png; do sips -Z 128 $f; done"), "运行 sips…")
    }

    func testShellWrapperUnwrap() {
        XCTAssertEqual(title(#"/bin/zsh -lc "export A=1 && swift build""#), "运行 swift…")
    }
}
