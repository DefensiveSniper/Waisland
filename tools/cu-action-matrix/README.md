# CU 动作矩阵

逐个动作验证「模型发起调用 → 内核执行 → 靶子 app 真实收到」，零真实 token，可重复。

```
python3 tools/cu-action-matrix/matrix.py            # 直调面 + exec 面
python3 tools/cu-action-matrix/matrix.py --mode exec --json "${TMPDIR:-/tmp}/wai-matrix-result.json"
```

- 假网关按轮回放工具调用；靶子 `WaiMatrixTarget` 把自己收到的每个输入落盘（JSONL），作为地面真值，与工具自述分开核对。
- 每个用例显示**可调用**、**断言**、工具自述的 `effect` / `path`（exec 面）。动作断言核对靶子 JSONL；条件等待核对 `matched` / `timed_out`，并验证未匹配等待会停止批量后续动作。
- 坐标动作前重新调用 `get_app_state`，再从该次快照的元素中心生成坐标；AX 元素索引仍可供后续动作使用。
- `set_value` 与选区 `type_text` 核对字段终值及回读；原始按键和 Unicode 输入核对靶子收到的次数。`execution` 表示 API 接受或事件投递，`effect` 表示 AX 观察，两者分别记录。
- 靶子用 `open -g` 后台启动：全程不激活任何 app、不移动真实光标，测的就是后台投递。
- 需要 Accessibility 授权的终端；运行期间不要亲手操作靶子窗口（会触发 user_yield 让位）。
- 内核二进制按 `WAI_APP_SERVER` env → `wai/target/debug` → `release` → app 包的顺序解析；改内核后先 `cargo build -p wai-app-server`。
- `--center-space pixel`：`elements_json` 的 `center` 已与 x/y 同为截图像素坐标时使用。

新增动作时在 `matrix.py` 的 `CASES` 加一行，并在 `MatrixTarget.swift` 里让对应控件把收到的输入 `record` 出来。

exec 逐步输出结果；运行时中断时保留已完成步骤，并打印 app-server 诊断。条件等待覆盖普通文本匹配、`id:<identifier>` 精确身份匹配及零与非零超时；旧坐标用例要求两次点击请求只有第一次送达。辅助功能授权缺失会终止矩阵并报告阻塞。
