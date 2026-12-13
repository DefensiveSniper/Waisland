本目录仅用于开发过程中多次使用的工具脚本

- `re/machdis.py` — 带符号 / 字符串 / objc 注解的 arm64 Mach-O 反汇编器，逆向 Codex
  Computer Use 一类 Swift 二进制时用。用法见文件头。
- `rm-rust-fn.py` — 按函数名从 Rust 文件剜除整个函数(含其上方属性与文档注释)。
  内核裁剪时批量摘测试用,大括号配平定位函数体。用法见文件头。
- `hid-pollution-probe.swift` — 验证 post_to_pid 合成按键是否重置 HIDSystemState 的硬件键盘
  空闲计时。`swift tools/hid-pollution-probe.swift` 直接跑,需辅助功能授权。
- `evolve/analyze.py` — 扫 `~/.wai/sessions` 的真实会话,出「挣扎→成功」发现报告,`--emit` 落 episodes。
- `eventkit-mcp-smoke.py` — 岛内 `/mcp` 日历与提醒工具冒烟:默认只读核对工具面与三个查询;`--write` 在 2030 年
  建一条测试日程和提醒做增改查删往返。不想动正在用的岛时配无界面实例跑,用法见文件头。

- `prompt-lab/` — system 指令与 assistant 第一人称声明的双栏 LLM 对比实验，支持 Chat / Text Completions。用法见目录内 README。
