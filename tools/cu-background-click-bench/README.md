# CU 后台点击离屏基准

确定性验证 `computer` 工具的窗口定向鼠标输入：目标 app 在后台时点击送达、真实光标不动、用户前台不变、turn 结束撤销合成焦点，以及自制光标在 CU 开始时收到目标窗口。零真实 token，可重复。

## 跑法

```
python3 tools/cu-background-click-bench/bench.py
```

- 需要 Accessibility 授权的终端（终端派生进程 AXIsProcessTrusted=true）。
- 内核二进制按 `WAI_APP_SERVER` env → `wai/target/debug` → `release` → app 包的顺序解析；改内核后先 `cargo build -p wai-app-server`。
- 运行约 15s，屏幕右下角会出现「WaiClickTarget」小窗口（`swiftc` 编译缓存在 `$TMPDIR/wai-click-bench/`）。运行期间不要点它；动鼠标只会让「前台/光标」两项判为 SKIP。
- 结束后自动删除本次会话的 `~/.wai/computer-events`、`~/.wai/computer-sessions` 与截图目录；rollout 落在临时目录并删除。

## 验证什么

假网关按轮回放：`get_app_state` → 对靶子视图双击 → 右键 → 收尾。

| 检查 | 含义 |
|---|---|
| 光标 state 先于 get_app_state 返回 | 岛能在读树、截图之前拿到目标窗口号与 AX 逻辑边框 |
| 双击 / 右键送达 | 事件带窗口号与窗口内坐标，后台目标先被合成激活，点击不被当作激活点击吞掉 |
| turn 结束后合成焦点已撤销 | 靶子在最后一次点击后收到失活通知 |
| 用户前台 app 未被切换、真实光标未移动 | 只在运行期间没有硬件鼠标输入时判定 |

靶子启动时会自己成为真实前台，脚本会把前台还给原来的 app；还不回去就中止，避免把前台路径误当后台路径测。
