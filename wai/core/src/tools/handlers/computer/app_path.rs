//! 可执行路径 → app 包名的解析(纯函数,可单测)。
//!
//! 此前 `pid_of_app` / `list_apps` / `bundle_name_for_pid` 都按 `.app/Contents/MacOS/`
//! 硬子串匹配。**真实故障(2026-06-12)**:Microsoft Edge 的 code-sign-clone 机制把自己
//! 克隆到临时目录运行,主进程的 `proc_pidpath` 是
//! `…/code_sign_clone.Td9PBa/Microsoft Edge.app.bundle/Contents/MacOS/Microsoft Edge`
//! ——目录后缀是 **`.app.bundle`** 而非 `.app`,于是 Edge 在运行枚举里彻底隐身:
//! `list_apps` 不显示、`pid_of_app` 匹配不到 → 走「磁盘找 app + open -g + 轮询 6s」
//! 仍失败 → 模型报「Edge 没在运行」。该机制的目的是让磁盘上的 .app 可以在运行期间被
//! 自动更新(实测运行中 148.x、磁盘已 149.x),Chromium 系(Chrome/Edge/…)都可能启用。
//!
//! 这里统一解析规则:取路径中**最后一个**以 `.app` 或 `.app.bundle`(忽略大小写)结尾、
//! 且其后紧跟 `Contents/MacOS/` 的目录段,其主干名即包名。「最后一个」保证嵌套 Helper
//! (`….app/Contents/Frameworks/… Helper.app/Contents/MacOS/…`)取到的是最内层。

/// 忽略大小写地剥掉后缀;不匹配返回 None。仅按 ASCII 比较(".app"/".bundle" 均 ASCII)。
fn strip_suffix_ci<'a>(s: &'a str, suffix: &str) -> Option<&'a str> {
    if s.len() >= suffix.len() && s[s.len() - suffix.len()..].eq_ignore_ascii_case(suffix) {
        Some(&s[..s.len() - suffix.len()])
    } else {
        None
    }
}

/// 一个目录段的 `.app` 主干名:`Foo.app` → `Foo`;code-sign-clone 的 `Foo.app.bundle`
/// → `Foo`;其余 → None。
fn app_stem(seg: &str) -> Option<&str> {
    strip_suffix_ci(seg, ".app").or_else(|| strip_suffix_ci(seg, ".app.bundle"))
}

/// GUI 主可执行路径 → (包名, 可执行名),保留输入的大小写。
/// 要求:存在 `<Name>.app[.bundle]/Contents/MacOS/<exe>` 结构(取最内层)。
pub(crate) fn gui_bundle_and_exe(path: &str) -> Option<(String, String)> {
    let segs: Vec<&str> = path.split('/').collect();
    if segs.len() < 4 {
        return None;
    }
    // 倒序找最内层的 .app 段,其后须紧跟 contents/macos,且可执行名是最后一段。
    for i in (0..segs.len() - 3).rev() {
        if let Some(stem) = app_stem(segs[i])
            && segs[i + 1].eq_ignore_ascii_case("contents")
            && segs[i + 2].eq_ignore_ascii_case("macos")
        {
            let exe = *segs.last()?;
            if stem.is_empty() || exe.is_empty() {
                return None;
            }
            return Some((stem.to_string(), exe.to_string()));
        }
    }
    None
}

/// GUI 主可执行路径 → 它所在 `.app[.bundle]` 的根目录(取最内层,与 [`gui_bundle_and_exe`]
/// 同一规则)。框架识别要读这个目录下的 `Contents/Frameworks` 与 Info.plist。
pub(crate) fn bundle_root(path: &str) -> Option<&str> {
    let segs: Vec<&str> = path.split('/').collect();
    let i = (0..segs.len().checked_sub(3)?).rev().find(|&i| {
        app_stem(segs[i]).is_some_and(|s| !s.is_empty())
            && segs[i + 1].eq_ignore_ascii_case("contents")
            && segs[i + 2].eq_ignore_ascii_case("macos")
    })?;
    let len: usize = segs[..=i].iter().map(|s| s.len() + 1).sum::<usize>() - 1;
    Some(&path[..len])
}

/// 宽松版:路径中最后一个 `.app[.bundle]` 段的主干名(不要求 Contents/MacOS 结构)。
/// 供 `bundle_name_for_pid` 沿用旧语义(`.app/` 任意位置)并兼容 clone 形态。
pub(crate) fn bundle_stem(path: &str) -> Option<String> {
    path.split('/')
        .filter_map(app_stem)
        .next_back()
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
}

#[cfg(test)]
mod tests {
    use super::bundle_stem;
    use super::gui_bundle_and_exe;

    #[test]
    fn standard_app_layout() {
        let (b, e) =
            gui_bundle_and_exe("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
                .unwrap();
        assert_eq!(b, "Google Chrome");
        assert_eq!(e, "Google Chrome");
    }

    #[test]
    fn edge_code_sign_clone_is_recognized() {
        // 2026-06-12 实测的 Edge 主进程真实路径(自更新后的 code-sign clone)。
        let p = "/private/var/folders/s4/2ny1cfxj5mq23j62c2k6_2x00000gn/X/com.microsoft.edgemac.code_sign_clone/code_sign_clone.Td9PBa/Microsoft Edge.app.bundle/Contents/MacOS/Microsoft Edge";
        let (b, e) = gui_bundle_and_exe(p).unwrap();
        assert_eq!(b, "Microsoft Edge");
        assert_eq!(e, "Microsoft Edge");
        assert_eq!(bundle_stem(p).as_deref(), Some("Microsoft Edge"));
    }

    #[test]
    fn nested_helper_resolves_to_innermost_bundle() {
        let p = "/Applications/Microsoft Edge.app/Contents/Frameworks/Microsoft Edge Framework.framework/Versions/1/Helpers/Microsoft Edge Helper (Renderer).app/Contents/MacOS/Microsoft Edge Helper (Renderer)";
        let (b, e) = gui_bundle_and_exe(p).unwrap();
        assert_eq!(b, "Microsoft Edge Helper (Renderer)");
        assert!(e.to_lowercase().contains("helper"));
    }

    #[test]
    fn claude_renderer_helper_exe_lacks_helper_but_bundle_has_it() {
        // 2026-07-05 实录 problem1 真根因:Claude 渲染进程的可执行名是裸 "Claude"
        // (不含 "helper"),只有 .app 包名含 "helper"。app_pid_candidates / list_apps 的 Helper
        // 判定因此**必须查包名**——否则 `exe == "claude"` 会精确命中这个无窗渲染进程。
        let p = "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude";
        let (b, e) = gui_bundle_and_exe(p).unwrap();
        assert_eq!(b, "Claude Helper (Renderer)");
        assert_eq!(e, "Claude");
        assert!(!e.to_lowercase().contains("helper"), "exe 不含 helper —— 正是坑所在");
        assert!(b.to_lowercase().contains("helper"), "包名含 helper —— 过滤必须据此");
        // 主进程对照:包名/exe 均为 "Claude",不该被 Helper 过滤掉。
        let (mb, me) = gui_bundle_and_exe("/Applications/Claude.app/Contents/MacOS/Claude").unwrap();
        assert_eq!(mb, "Claude");
        assert_eq!(me, "Claude");
    }

    #[test]
    fn non_gui_paths_are_rejected() {
        assert!(gui_bundle_and_exe("/usr/libexec/spotlightknowledged").is_none());
        assert!(gui_bundle_and_exe("/Applications/Foo.app/Contents/Resources/x").is_none());
        assert!(bundle_stem("/usr/bin/zsh").is_none());
    }
}
