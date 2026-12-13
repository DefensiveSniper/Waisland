# CU 长链路离屏基准（code mode）

确定性验证「CU code-first 导流 + exec 程序内自主编排」全链路，零真实 token，可重复。
取代早年的 apple_music 真机基准作为回归基线。

## 跑法

```
python3 tools/cu-code-mode-bench/bench.py
```

- 需要 Accessibility 授权的终端（终端派生进程 AXIsProcessTrusted=true）。
- 运行 ~25s，会短暂弹出一个「WaiBenchTarget」小窗口（靶子 app，随跑随建，`swiftc` 编译缓存在 `$TMPDIR/wai-bench-target/`）。**运行期间不要亲手操作该窗口**（触发 user_yield 让位会中止 cell——那是另一条被测路径，不是这条基准的）。
- 内核二进制按 `WAI_APP_SERVER` env → `wai/target/debug` → `release` → app 包的顺序解析；改内核后先 `cargo build -p wai-app-server`。

## 验证什么

假网关按轮回放三步（模型零参与）：

1. **直调变更类 click** → 断言被 R2 code-first 拦截，自纠文案与 `computer_code_first` 逃生口在场；
2. **exec 程序**（15 个嵌套 computer 调用：5 项 × set_value/click/get_app_state）→ 断言单轮完成、程序消费结构化 `elements` 数组（含独立 `value` 字段）完成 `count: 5` 的结构化验证循环；
3. 收尾。

轮次账：整条链路 **3 个模型轮**，直调形态同任务 ≈ 2+3N=17 轮。

## --live 模式

```
python3 tools/cu-code-mode-bench/bench.py --live
```

走真实网关与真实模型（**耗 token**），只发任务 prompt，观察模型是否自发用 exec 编排（R1 服从率），从 `~/.wai/computer-events` 统计动作数。默认不跑。

## 父子树接线验证

```
python3 tools/cu-code-mode-bench/verify-tree-wiring.py
```

在基准之上再抓 `WAI_CURSOR_SINK` 的四条信号（`cell` / `nested` / `step` / `cellEnd`），
核对岛侧父子树所依赖的归属是否闭合：cell 带 exec callId 与 JS 源码、每个嵌套调用都归属到
已知 cell、cell 内的 CU 动作都带 cell、cell 有终态。

注意：直调动作（含被 code-first 拦下的）本就不属于任何 cell，`step` 里少一条带 cell 的是正常的。
