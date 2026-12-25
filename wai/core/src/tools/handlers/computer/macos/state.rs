use super::*;

const SETTLE_INTERVAL_MS: u64 = 45;
const SETTLE_FP_MAX_NODES: usize = 300;
const SETTLE_FP_MAX_DEPTH: usize = 25;

pub(super) unsafe fn fingerprint(win: AxRef) -> u64 {
    unsafe { fingerprint_nodes(win) }.0
}

/// 指纹连同参与计算的节点数(封顶 `SETTLE_FP_MAX_NODES`)。
unsafe fn fingerprint_nodes(win: AxRef) -> (u64, usize) {
    use std::collections::hash_map::DefaultHasher;
    use std::hash::Hasher;
    let mut hasher = DefaultHasher::new();
    let mut budget = SETTLE_FP_MAX_NODES;
    unsafe { fp_node(win, 0, &mut budget, &mut hasher) };
    (hasher.finish(), SETTLE_FP_MAX_NODES - budget)
}

/// Hashes one node and recurses into its children. Never releases `el` (the
/// caller owns it); children are retained by `children()` and released here.
unsafe fn fp_node(
    el: AxRef,
    depth: usize,
    budget: &mut usize,
    hasher: &mut std::collections::hash_map::DefaultHasher,
) {
    use std::hash::Hasher;
    if *budget == 0 || depth >= SETTLE_FP_MAX_DEPTH {
        return;
    }
    *budget -= 1;
    if let Some(role) = unsafe { copy_str_attr(el, "AXRole") } {
        hasher.write(role.as_bytes());
    }
    if let Some(title) = unsafe { copy_str_attr(el, "AXTitle") } {
        hasher.write(title.as_bytes());
    }
    hasher.write_u8(0xff); // node separator
    for child in unsafe { children(el) } {
        unsafe { fp_node(child, depth + 1, budget, hasher) };
        unsafe { CFRelease(child as CFTypeRef) };
    }
}

/// Polls the window fingerprint until it stops changing or `budget_ms` passes.
/// Returns true if the UI settled, false if it timed out still changing.
pub(super) fn settle_window(win: AxRef, budget_ms: u64) -> bool {
    let _t = timing::start("settle_ms");
    let mut prev = unsafe { fingerprint(win) };
    let mut waited = 0u64;
    while waited < budget_ms {
        std::thread::sleep(std::time::Duration::from_millis(SETTLE_INTERVAL_MS));
        waited += SETTLE_INTERVAL_MS;
        let cur = unsafe { fingerprint(win) };
        if cur == prev {
            return true;
        }
        prev = cur;
    }
    false
}

/// 要树之后等它灌进来:先等节点数明显涨过唤醒前(Chromium 有 2s 防抖,Electron 实测 2–7s;
/// 只看指纹会被唤醒前的零星变动骗过,提前收工),涨了再按常规 settle 收尾。
/// 始终没涨 = 这个 app 没响应,如实返回「已稳定」。
pub(super) fn wait_for_tree(win: AxRef, budget_ms: u64) -> bool {
    let _t = timing::start("ax_wake_ms");
    let before = unsafe { fingerprint_nodes(win) }.1;
    let started = std::time::Instant::now();
    let budget = std::time::Duration::from_millis(budget_ms);
    while started.elapsed() < budget {
        std::thread::sleep(std::time::Duration::from_millis(150));
        if unsafe { fingerprint_nodes(win) }.1 > before + 5 {
            let left = budget.saturating_sub(started.elapsed()).as_millis() as u64;
            return settle_window(win, left.max(300));
        }
    }
    true
}

/// Recursively walk `el` (owned, +1). Indexed elements are kept in `entries`
/// for actions and in `elements` for compact rendering/search.
unsafe fn walk(
    el: AxRef,
    depth: usize,
    entries: &mut Vec<Entry>,
    elements: &mut Vec<ElementInfo>,
    indexed_limit_hit: &mut bool,
) {
    if entries.len() >= MAX_INDEXED_ELEMENTS {
        *indexed_limit_hit = true;
        unsafe { CFRelease(el as CFTypeRef) };
        return;
    }
    if depth >= MAX_DEPTH {
        unsafe { CFRelease(el as CFTypeRef) };
        return;
    }
    let role = unsafe { copy_str_attr(el, "AXRole") }.unwrap_or_default();
    let actions = unsafe { action_names(el) };
    let label = element_label(el);
    let interactive = is_interactive(&role, &actions);
    let mut kept = false;

    if interactive || !label.is_empty() {
        let idx = entries.len();
        let center = unsafe { center_of(el) };

        let press = actions.iter().any(|a| a == "AXPress");
        let settable = unsafe { is_settable(el, "AXValue") };
        let disabled = unsafe { copy_bool_attr(el, "AXEnabled") } == Some(false);
        let selected = unsafe { copy_bool_attr(el, "AXSelected") } == Some(true);
        let identifier = unsafe { copy_str_attr(el, "AXIdentifier") }.map(|i| truncate(&i, 60));
        let mark = interactive || press || settable;
        let title = element_title(el);
        let key = format!(
            "{depth}|{role}|{}|{title}",
            identifier.as_deref().unwrap_or("")
        );
        elements.push(ElementInfo {
            index: idx,
            depth,
            role: role.clone(),
            label: label.clone(),
            identifier,
            actions: actions.clone(),
            disabled,
            selected,
            editable: settable,
            center,
            mark,
            source: ElementSource::Ax,
            key,
        });
        // Plain text nodes are in the tree but don't get a screenshot mark;
        // `mark` is carried on the parallel ElementInfo (used for Set-of-Marks).
        entries.push(Entry {
            ax: SendRef(el),
            center,
            frame: unsafe { ax_frame(el) },
        });
        kept = true;
    }

    let kids = unsafe { children(el) };
    let child_depth = if kept { depth + 1 } else { depth };
    for k in kids {
        unsafe { walk(k, child_depth, entries, elements, indexed_limit_hit) };
    }

    if !kept {
        unsafe { CFRelease(el as CFTypeRef) };
    }
}

unsafe fn walk_windows(
    windows: Vec<SendRef>,
    entries: &mut Vec<Entry>,
    elements: &mut Vec<ElementInfo>,
    indexed_limit_hit: &mut bool,
) {
    let _t = timing::start("ax_walk_ms");
    for w in windows {
        if entries.len() >= MAX_INDEXED_ELEMENTS {
            *indexed_limit_hit = true;
            break;
        }
        let raw = w.0;
        std::mem::forget(w); // transfer the +1 to walk (it consumes the ref)
        unsafe { walk(raw, 0, entries, elements, indexed_limit_hit) };
    }
}

pub(super) struct IndexedWindows {
    pub(super) windows: Vec<SendRef>,
    /// 判废数 —— 调用方据此在状态文本里声明锚点降级,不让失败静默发生。
    rejected: usize,
}

/// 一个 AX 窗口在「和窗口服务器对账」之后的处置。
#[derive(Debug, PartialEq, Eq)]
enum WindowVerdict {
    /// 账对上了:可以当锚(截图 window_id + 坐标 region 都挂它)。
    Anchorable,
    /// 对不上账但也不能证伪(拿不到窗口号/窗口服务器里查不到):进树可以,当锚不行。
    TreeOnly,
    /// 不是这个 app 的窗口:既不当锚也不进树。
    Foreign,
}

unsafe fn classify_window(w: AxRef, pid: i32) -> WindowVerdict {
    let is_sharing = unsafe { is_system_sharing_window(w) };
    let wid = unsafe { window_id_of(w) };
    let cg = wid.and_then(|id| unsafe { cg_window_owner_and_layer(id) });
    window_verdict(pid, wid.is_some(), cg, is_sharing)
}

/// `classify_window` 的**纯判据**部分(I/O 已在外面取好,便于单测覆盖各种组合)。
fn window_verdict(
    pid: i32,
    has_window_id: bool,
    cg: Option<(i32, i32)>,
    is_sharing: bool,
) -> WindowVerdict {
    if is_sharing {
        return WindowVerdict::Foreign; // 快路径:认名字(Apple 改名即失效,故只作快路径)
    }
    if pid <= 0 {
        return WindowVerdict::Anchorable;
    }
    if !has_window_id {
        return WindowVerdict::TreeOnly; // 核不了账的窗口不配当锚
    }
    match cg {
        Some((owner, layer)) if owner == pid && layer == 0 => WindowVerdict::Anchorable,
        Some(_) => WindowVerdict::Foreign,
        // 窗口服务器里查不到(刚关闭/竞态):不能证伪,但也不能当锚。
        None => WindowVerdict::TreeOnly,
    }
}

#[cfg(test)]
mod window_verdict_tests {
    use super::WindowVerdict;
    use super::window_verdict;

    const PID: i32 = 4242;

    #[test]
    fn a_window_the_window_server_agrees_is_ours_can_anchor() {
        assert_eq!(
            window_verdict(PID, true, Some((PID, 0)), false),
            WindowVerdict::Anchorable
        );
    }

    #[test]
    fn a_window_owned_by_another_process_is_foreign() {
        assert_eq!(
            window_verdict(PID, true, Some((1, 0)), false),
            WindowVerdict::Foreign
        );
    }

    #[test]
    fn the_sharing_indicator_is_rejected_by_name_before_any_lookup() {
        assert_eq!(
            window_verdict(PID, true, Some((PID, 0)), true),
            WindowVerdict::Foreign
        );
    }

    #[test]
    fn a_window_we_cannot_cross_check_may_be_walked_but_never_anchors() {
        // 拿不到窗口号(私有 API 失败)
        assert_eq!(
            window_verdict(PID, false, None, false),
            WindowVerdict::TreeOnly
        );
        // 有窗口号,但窗口服务器里查不到(刚关闭/竞态)
        assert_eq!(
            window_verdict(PID, true, None, false),
            WindowVerdict::TreeOnly
        );
    }

    #[test]
    fn doubtful_windows_are_kept_but_never_land_first() {
        let (kept, rejected) = super::partition_by_verdict(vec![
            ("doubtful", WindowVerdict::TreeOnly),
            ("foreign", WindowVerdict::Foreign),
            ("ours", WindowVerdict::Anchorable),
        ]);
        assert_eq!(kept, vec!["ours", "doubtful"], "锚必须是对得上账的那个");
        assert_eq!(rejected, 1);
    }
}

/// 窗口服务器眼里该窗口的属主 pid 与层级;`None` = 查不到。
pub(super) unsafe fn cg_window_owner_and_layer(id: u32) -> Option<(i32, i32)> {
    const INCLUDING_WINDOW: u32 = 8; // kCGWindowListOptionIncludingWindow
    let arr = unsafe { CGWindowListCopyWindowInfo(INCLUDING_WINDOW, id) };
    if arr.is_null() {
        return None;
    }
    let mut out = None;
    if unsafe { CFArrayGetCount(arr) } > 0 {
        let dict = unsafe { CFArrayGetValueAtIndex(arr, 0) } as *const c_void;
        if !dict.is_null()
            && unsafe { window_dict_i32(dict, kCGWindowNumber) } == Some(id as i32)
            && let Some(owner) = unsafe { window_dict_i32(dict, kCGWindowOwnerPID) }
        {
            let layer = unsafe { window_dict_i32(dict, kCGWindowLayer) }.unwrap_or(0);
            out = Some((owner, layer));
        }
    }
    unsafe { CFRelease(arr as CFTypeRef) };
    out
}

pub(super) unsafe fn windows_to_index(app: AxRef, pid: i32, multi_window: bool) -> IndexedWindows {
    let raw = if multi_window {
        unsafe { app_windows_key_first(app) }
    } else {
        match unsafe { key_window(app) } {
            Some(w) => vec![SendRef(w)],
            None => Vec::new(),
        }
    };
    // 对账:通过的可当锚,存疑的只进树,判废的直接丢(SendRef 的 Drop 负责还引用)。
    let judged: Vec<(SendRef, WindowVerdict)> = raw
        .into_iter()
        .map(|w| {
            let verdict = unsafe { classify_window(w.0, pid) };
            (w, verdict)
        })
        .collect();
    let (windows, rejected) = partition_by_verdict(judged);
    IndexedWindows { windows, rejected }
}

/// 按判决分拣:留下的排成「可锚在前、存疑在后」,返回判废数(纯逻辑,便于单测)。
/// 存疑窗口排在可锚窗口之后 —— `windows[0]` 才是锚,这一步就是「不当锚」的落实。
fn partition_by_verdict<T>(judged: Vec<(T, WindowVerdict)>) -> (Vec<T>, usize) {
    let (mut anchorable, mut tree_only) = (Vec::new(), Vec::new());
    let mut rejected = 0usize;
    for (item, verdict) in judged {
        match verdict {
            WindowVerdict::Anchorable => anchorable.push(item),
            WindowVerdict::TreeOnly => tree_only.push(item),
            WindowVerdict::Foreign => rejected += 1,
        }
    }
    anchorable.append(&mut tree_only);
    (anchorable, rejected)
}

unsafe fn is_system_sharing_window(w: AxRef) -> bool {
    const SHARING_BUTTON: &str = "WindowSharingSessionButton";
    if w.is_null() {
        return false;
    }
    let Some(arr) = (unsafe { copy_attr(w, "AXChildren") }) else {
        return false;
    };
    let a = arr as CFArrayRef;
    let n = unsafe { CFArrayGetCount(a) };
    // 注入窗口只挂那一颗按钮;真实窗口的子树远不止此,超过两个就不是它。
    let hit = (1..=2).contains(&n)
        && (0..n).any(|i| {
            let c = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
            !c.is_null() && element_title(c) == SHARING_BUTTON
        });
    unsafe { CFRelease(arr) };
    hit
}

fn omniparser_min_marks() -> usize {
    flags::meta_u64("omniparser_min_marks", 30) as usize
}

/// 窗口区域内可标号的 AX 元素数。视觉回退与「唤醒成功」共用这一把尺。
fn marks_in_region(elements: &[ElementInfo], region: Option<(f64, f64, f64, f64)>) -> usize {
    elements
        .iter()
        .filter(|e| e.mark)
        .filter(|e| match (e.center, region) {
            (Some((cx, cy)), Some((rx, ry, rw, rh))) => {
                cx >= rx && cx <= rx + rw && cy >= ry && cy <= ry + rh
            }
            (_, None) => true,
            (None, _) => false,
        })
        .count()
}

/// 取「模型将看到的那张窗口截图」的干净 PNG 字节(标注前),发给 OmniParser。
/// Frames 路径把 view(≤1400 RGBA)编码成 PNG;CLI 路径本就是 PNG,克隆即可。
fn clean_png_for_vision(cap: &Captured) -> Option<Vec<u8>> {
    let _t = timing::start("vision_png_ms");
    match cap {
        Captured::Frames { view, .. } => rgba_to_png(view),
        Captured::Png(png) => Some(png.clone()),
    }
}

fn inject_vision_elements(
    scope: &ComputerScope,
    boxes: &[omniparser::VisionBox],
    region: Option<(f64, f64, f64, f64)>,
    elements: &mut Vec<ElementInfo>,
    entries: &mut Vec<Entry>,
    id_to_pos: &mut std::collections::HashMap<usize, usize>,
) -> String {
    let Some((rx, ry, rw, rh)) = region else {
        return String::new();
    };
    let base = tree_diff::reserve_ids(&scope.session_id, &scope.thread_id, boxes.len());
    // entries 与 elements 全程并行(同下标同元素),注入时对齐推入两者。
    for (i, b) in boxes.iter().enumerate() {
        let cx = rx + ((b.nx1 + b.nx2) / 2.0) * rw;
        let cy = ry + ((b.ny1 + b.ny2) / 2.0) * rh;
        let id = base + i;
        let label = if b.label.is_empty() {
            format!("视觉目标#{i}")
        } else {
            b.label.clone()
        };
        let pos = entries.len();
        entries.push(Entry {
            ax: SendRef(std::ptr::null()),
            center: Some((cx, cy)),
            frame: Some((
                rx + b.nx1 * rw,
                ry + b.ny1 * rh,
                (b.nx2 - b.nx1) * rw,
                (b.ny2 - b.ny1) * rh,
            )),
        });
        elements.push(ElementInfo {
            index: id,
            depth: 0,
            role: "VisionTarget".to_string(),
            label,
            identifier: None,
            actions: vec!["click".to_string()],
            disabled: false,
            selected: false,
            editable: false,
            center: Some((cx, cy)),
            mark: true,
            source: ElementSource::Vision,
            key: format!("vision|{}|{:.0}|{:.0}", b.kind, cx, cy),
        });
        id_to_pos.insert(id, pos);
    }
    let mut block = String::new();
    if !boxes.is_empty() {
        block.push_str(
            "\n\n<vision_elements note=\"以下目标来自截图视觉解析，source=vision；编号定位到区域中心。状态改变后需要 get_app_state 刷新视觉目标。\">\n",
        );
        for (i, b) in boxes.iter().enumerate() {
            block.push_str(&format!("{} [{}] {}\n", base + i, b.kind, b.label));
        }
        block.push_str("</vision_elements>");
    }
    block
}

// MARK: - get_app_state

pub(super) fn get_app_state(
    scope: &ComputerScope,
    app_arg: Option<&str>,
    disable_diff: bool,
    include_vision: bool,
) -> Result<ActionResult, String> {
    if unsafe { AXIsProcessTrusted() } == 0 {
        return Err("Accessibility permission is not granted. Grant it in System Settings ▸ Privacy & Security ▸ Accessibility, then retry.".to_string());
    }
    // 物理输入让位:在本 turn「读状态」之时记录真实光标基线,后续动作据此判断用户是否
    // 在中途亲手接管(wai 自己从不移动真实光标)。
    user_yield::arm(&scope.turn_id);
    let ResolvedApp {
        element: app,
        pid,
        candidates: app_candidates,
    } = unsafe { resolve_app(app_arg) }?;
    let bundle = (pid > 0).then(|| bundle_name_for_pid(pid)).flatten();
    let label = unsafe { copy_str_attr(app, "AXTitle") }
        .or_else(|| bundle.clone())
        .or_else(|| app_arg.map(str::to_string))
        .unwrap_or_else(|| "app".to_string());
    let manual = bundle.as_deref().and_then(app_instructions);
    let profile = (flags::feature_enabled("web_ax_enable", true) && pid > 0)
        .then(|| bundle_root_for_pid(pid))
        .flatten()
        .map(|root| ax_wake::profile(&root))
        .filter(|p| p.enabled);
    // Chromium 可能空闲后自己关掉无障碍(未证实),每次读都重新宣告;开着时是空操作、不用等。
    if profile
        .as_ref()
        .is_some_and(|p| p.framework == ax_wake::Framework::Chromium)
    {
        unsafe { set_wake_attr(app, "AXEnhancedUserInterface") };
    }
    let multi_window = flags::feature_enabled("multi_window", true);
    let IndexedWindows {
        windows,
        rejected: rejected_windows,
    } = unsafe { windows_to_index(app, pid, multi_window) };
    let cg_fallback = if windows.is_empty() && pid > 0 {
        unsafe { cg_window_fallback_rated(pid) }
    } else {
        None
    };
    let anchor_trusted = cg_fallback.is_none_or(|(_, _, trusted)| trusted);
    // 读树、截图要花时间,先让岛把自制光标放到目标窗口上:CU 一开始用户就能看见。
    let (early_window, early_frame) = match windows.first() {
        Some(key) => unsafe { (window_id_of(key.0), ax_frame(key.0)) },
        None => (
            cg_fallback.map(|(wid, _, _)| wid),
            // 不可信的缩略图几何不喂给岛 —— 喂了光标就画到侧边条那个小块上。
            cg_fallback.and_then(|(_, rect, trusted)| trusted.then_some(rect)),
        ),
    };
    cursor_sink::emit_state(cursor_sink::Ctx {
        thread: &scope.thread_id,
        app: bundle.as_deref(),
        pid: (pid > 0).then_some(pid),
        window: early_window,
        frame: early_frame,
        cell: scope.code_mode_cell.as_deref(),
        history: scope.history.as_ref(),
    });

    let mut entries: Vec<Entry> = Vec::new();
    let mut elements: Vec<ElementInfo> = Vec::new();
    let mut indexed_limit_hit = false;
    let mut region: Option<(f64, f64, f64, f64)> = None;
    let mut window_id: Option<u32> = None;
    let mut no_key_window = false;
    let mut settled = true;

    if windows.is_empty() {
        no_key_window = true;
        if let Some((wid, rect, trusted)) = cg_fallback {
            window_id = Some(wid);
            // 不可信几何不当坐标锚:截图/坐标映射全部让位,只保留窗口身份。
            region = trusted.then_some(rect);
        }
    } else {
        // The key window (first) anchors settle + screenshot region + window id.
        let key = windows[0].0;
        settled = settle_window(key, settle_budget::budget_ms(bundle.as_deref()));
        if let (Some((x, y)), Some((w, h))) =
            (unsafe { copy_point_attr(key, "AXPosition") }, unsafe {
                copy_size_attr(key, "AXSize")
            })
        {
            region = Some((x, y, w, h));
        }
        // CGWindowID so we can screenshot THIS window even if it's behind the
        // user's foreground app (no focus steal, no disturbance).
        window_id = unsafe { window_id_of(key) };
        // Walk every gathered window (key first); consumes the window refs.
        unsafe { walk_windows(windows, &mut entries, &mut elements, &mut indexed_limit_hit) };
    }

    // 窗口稀疏就按框架向 app 要一次树(每个 pid 只要一次)。成败用视觉回退的同一把尺判。
    let mut wake_note = None;
    if let Some(p) = profile.as_ref()
        && flags::feature_enabled("ax_wake_runtime", true)
        && !no_key_window
        && marks_in_region(&elements, region) < omniparser_min_marks()
        && ax_wake::first_attempt_for_pid(pid)
        // 框架未知:只在 app 明确接受 Manual 时兜底(原生 app 会拒绝,不白等)。
        && let Some(wake) = p.wake.or_else(|| {
            unsafe { is_settable(app, "AXManualAccessibility") }.then_some(ax_wake::Wake::Manual)
        })
        && let Some(attr) = wake.attr()
    {
        let windows2 = unsafe { windows_to_index(app, pid, multi_window) }.windows;
        if let Some(key2) = windows2.first().map(|w| w.0) {
            cursor_sink::emit_status(&scope.thread_id, &format!("正在请求「{label}」暴露界面结构…"));
            let before = marks_in_region(&elements, region);
            unsafe { set_wake_attr(app, attr) };
            settled = wait_for_tree(key2, flags::meta_u64("ax_wake_budget_ms", 8000));
            entries = Vec::new(); // 旧 entries 随 drop 释放其持有的 AX ref
            elements = Vec::new();
            indexed_limit_hit = false;
            unsafe { walk_windows(windows2, &mut entries, &mut elements, &mut indexed_limit_hit) };
            let after = marks_in_region(&elements, region);
            let ok = after >= omniparser_min_marks();
            if let Some(id) = p.bundle_id.as_deref() {
                ax_wake::record(&ax_wake::Observation {
                    bundle_id: id,
                    name: &label,
                    app_version: p.version.as_deref(),
                    framework: p.framework.as_str(),
                    wake: wake.as_str(),
                    verified: if ok { "ok" } else { "failed" },
                    before,
                    after,
                });
            }
            eprintln!(
                "[computer] ax wake pid {pid} ({}, {attr}): {before} -> {after} marks",
                p.framework.as_str()
            );
            wake_note = Some(if ok {
                format!("(note: asked {label} to expose its accessibility tree ({attr}): {before} → {after} interactive elements; the tree above is the woken one)")
            } else {
                format!("(note: asked {label} to expose its accessibility tree ({attr}) but it stayed sparse ({before} → {after}); use the visual targets / screenshot)")
            });
            // CEF 运行时要不出来:只剩带参重启这条路,先问用户(或按已记住的选择)。
            if !ok
                && p.framework == ax_wake::Framework::Cef
                && p.relaunch != ax_wake::Relaunch::Never
                && flags::feature_enabled("ax_wake_cef_relaunch", true)
            {
                unsafe { CFRelease(app as CFTypeRef) };
                let ask = ax_wake::RelaunchAsk {
                    pid,
                    root: p.root.clone(),
                    app: label.clone(),
                    bundle_id: p.bundle_id.clone(),
                };
                if p.relaunch == ax_wake::Relaunch::Always {
                    let relaunched = relaunch_with_ax_switch(&ask);
                    return get_app_state(scope, app_arg, disable_diff, include_vision)
                        .map(|r| with_relaunch_note(r, &ask.app, relaunched.err()));
                }
                return Ok(ActionResult::NeedsRelaunch(ask));
            }
        }
    }
    unsafe { CFRelease(app as CFTypeRef) };

    // Ids first (screenshot marks need them); the tree text is rendered after
    // capture, once the pixel mapping for `center` is known.
    let (plan, mut id_to_pos) = if no_key_window {
        (None, std::collections::HashMap::new())
    } else {
        let _t = timing::start("diff_ms");
        let (plan, id_to_pos) =
            tree_diff::assign_ids(&scope.session_id, &scope.thread_id, pid, &mut elements);
        (Some(plan), id_to_pos)
    };
    let ax_element_count = elements.len();
    let previous_visual = snapshots()
        .lock()
        .unwrap()
        .get(scope, pid)
        .map(|snapshot| (snapshot.clean_binding, snapshot.raw_screenshot.clone()));

    let mut captured = {
        let _t = timing::start("capture_ms");
        capture(region, window_id)
    };
    let off_shape = |cap: &Result<Captured, String>| match (cap, region) {
        (Ok(c), Some((_, _, w, h))) => !c.is_thumbnail_of(w) && !c.matches_shape_of(w, h),
        _ => false,
    };
    let mut shape_retries = 0u32;
    for delay_ms in [250u64, 700] {
        if !off_shape(&captured) {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(delay_ms));
        shape_retries += 1;
        captured = capture(region, window_id);
    }
    let captured = match (captured, region) {
        (Ok(cap), Some((_, _, w, _))) if cap.is_thumbnail_of(w) => Err(
            "the window sits in the Stage Manager strip, where only a thumbnail can be captured"
                .to_string(),
        ),
        (Ok(cap), Some((_, _, w, h))) if !cap.matches_shape_of(w, h) => {
            let px = cap
                .pixel_size()
                .map(|(pw, ph)| format!("{pw}x{ph} px"))
                .unwrap_or_else(|| "unknown size".to_string());
            event_stream::record(
                scope,
                "capture_rejected",
                event_stream::EventCtx {
                    app: bundle.clone(),
                    pid: (pid > 0).then_some(pid),
                    detail: Some(format!(
                        "captured {px} for a {w:.0}x{h:.0} pt window frame (window {}), after {shape_retries} retries",
                        window_id.map_or_else(|| "-".to_string(), |id| id.to_string())
                    )),
                    ..Default::default()
                },
                false,
                "capture shape does not match the window frame",
                0,
            );
            Err(format!(
                "WAI's own window capture came back in the wrong shape even after {shape_retries} retries — a transient glitch on WAI's side (it happens while macOS attaches its screen-sharing indicator to the window), not anything covering the window. Do not ask the user to move or close anything; call get_app_state again in a few seconds"
            ))
        }
        (other, _) => other,
    };

    let ax_marks_in_region = marks_in_region(&elements, region);
    let mut vision_block = String::new();
    if omniparser::enabled()
        && region.is_some()
        && (include_vision || no_key_window || ax_marks_in_region < omniparser_min_marks())
        && let Ok(cap) = &captured
        && let Some(png) = clean_png_for_vision(cap)
        && let Some(boxes) = omniparser::parse(&png)
    {
        vision_block = inject_vision_elements(
            scope,
            &boxes,
            region,
            &mut elements,
            &mut entries,
            &mut id_to_pos,
        );
    }
    if include_vision && vision_block.is_empty() {
        vision_block = "\n\n(visual detection returned no targets; use the screenshot and available AX elements)".into();
    }
    let marks: Vec<(usize, (f64, f64))> = elements
        .iter()
        .filter_map(|e| {
            if e.mark {
                e.center.map(|c| (e.index, c))
            } else {
                None
            }
        })
        .filter(|(_, (cx, cy))| match region {
            Some((rx, ry, rw, rh)) => *cx >= rx && *cx <= rx + rw && *cy >= ry && *cy <= ry + rh,
            None => true,
        })
        .collect();

    // The accessibility tree is the primary interface — a screenshot failure
    // (e.g. Screen Recording off) is NON-fatal. 标注消费上面拍好的 captured。
    let (raw_screenshot, clean_binding, visual_evidence, image) = match captured {
        Ok(Captured::Frames { view, full }) => {
            let raw = RawScreenshot::rgba(full);
            let binding = VisualBinding::new(window_id, region, raw.pixel_size());
            let evidence = VisualEvidence::compare(
                previous_visual.as_ref().and_then(|(binding, image)| {
                    binding
                        .zip(image.as_ref())
                        .map(|(binding, image)| (binding, image))
                }),
                binding.map(|binding| (binding, &raw)),
            );
            let image = annotate_rgba(view, region, &marks);
            (Some(raw), binding, evidence, image)
        }
        Ok(Captured::Png(png)) => {
            let raw = RawScreenshot::png(png);
            let binding = VisualBinding::new(window_id, region, raw.pixel_size());
            let evidence = VisualEvidence::compare(
                previous_visual.as_ref().and_then(|(binding, image)| {
                    binding
                        .zip(image.as_ref())
                        .map(|(binding, image)| (binding, image))
                }),
                binding.map(|binding| (binding, &raw)),
            );
            let image = match &raw {
                RawScreenshot::Png(bytes) => annotate(bytes, region, &marks),
                RawScreenshot::Rgba(_) => unreachable!(),
            };
            (Some(raw), binding, evidence, image)
        }
        Err(e) => (None, None, VisualEvidence::Unobserved, Err(e)),
    };

    // Build the pixel→point map from the captured image size + window region.
    let view = match (&image, region) {
        (Ok((_, iw, ih)), Some((x, y, w, h))) => Some(PixelMap {
            x,
            y,
            w,
            h,
            img_w: *iw as f64,
            img_h: *ih as f64,
        }),
        _ => None,
    };
    let visual_target = VisualTargetState::observed(view.as_ref().and_then(|map| {
        VisualBinding::new(
            window_id,
            region,
            Some((map.img_w as u32, map.img_h as u32)),
        )
    }));

    let mut state_body = match &plan {
        None => {
            // 两种空树:有 CG 锚点(截图对准了该 app 的窗口,可按像素坐标操作)与真无窗。
            let hint = if ax_element_count < elements.len() {
                "(this window exposes visual indices detected from its screenshot; inspect source and verify results with a new observation)"
            } else if window_id.is_some() {
                "(this app does not expose an accessibility window tree, so there are NO element indices — but the screenshot below IS anchored to the app's on-screen window: act with x,y pixel coordinates read from it, and verify results from the next screenshot)"
            } else {
                "(no key window — app may be agent-only or have no open window)"
            };
            format!("App: {label}\n{hint}")
        }
        Some(plan) => {
            let _t = timing::start("diff_ms");
            tree_diff::render_state(
                &label,
                &elements[..ax_element_count],
                plan,
                indexed_limit_hit,
                disable_diff,
                view.as_ref(),
            )
        }
    };
    if ax_element_count < elements.len() {
        let (body, existing) = super::super::split_elements_json(&state_body)
            .unwrap_or_else(|| (state_body.clone(), serde_json::json!([])));
        let mut combined = existing.as_array().cloned().unwrap_or_default();
        let vision_json =
            element_snapshot::render_elements_json(&elements[ax_element_count..], view.as_ref());
        if let Ok(serde_json::Value::Array(vision)) = serde_json::from_str(&vision_json) {
            combined.extend(vision);
        }
        state_body = format!(
            "{body}\n\n<elements_json>{}</elements_json>",
            serde_json::json!(combined)
        );
    }
    state_body.push_str(&vision_block);

    let mut tree = String::new();
    if let Some(m) = manual {
        // 按 **app** 去重而非按 pid:app 冷启动/重启会换 pid,跟着 pid 走手册会反复重注。
        let app_key = bundle.as_deref().unwrap_or(&label).to_lowercase();
        let first_read = tree_diff::take_manual_slot(&scope.session_id, &scope.thread_id, &app_key);
        if first_read || disable_diff {
            tree.push_str(&format!(
                "<app_instructions>\n{}\n</app_instructions>\n\n",
                m.trim()
            ));
        }
    }
    tree.push_str(&state_body);
    tree.push_str("\n\n");
    tree.push_str(&visual_evidence.json_block());
    if !anchor_trusted {
        tree.push_str(&format!("\n\n(note: {UNTRUSTED_ANCHOR_HINT})"));
    }
    // 同名多进程:选了哪一个必须说出来。静默择一 = 一旦选错,模型和用户都无从发现。
    if app_candidates.len() > 1 {
        let others: Vec<String> = app_candidates
            .iter()
            .filter(|(p, _)| *p != pid)
            .map(|(p, path)| format!("pid {p} ({path})"))
            .collect();
        tree.push_str(&format!(
            "\n\n(note: {} running processes match this app name; acting on the frontmost one, pid {pid}. Others: {}. Pass a more specific `app` name to target a different one.)",
            app_candidates.len(),
            others.join(", ")
        ));
    }
    // 明示被排除的窗口，便于核对观察目标。
    if rejected_windows > 0 {
        let plural = if rejected_windows == 1 { "" } else { "s" };
        tree.push_str(&if no_key_window {
            format!(
                "\n\n(note: {rejected_windows} accessibility window{plural} reported by this app are not owned by it in the window server — they were skipped, and the screenshot is anchored on the window server's own window for this app instead)"
            )
        } else {
            format!(
                "\n\n(note: {rejected_windows} accessibility window{plural} reported by this app are not owned by it in the window server — they were skipped)"
            )
        });
    }
    if let Some(note) = wake_note {
        tree.push_str(&format!("\n\n{note}"));
    }
    if !settled {
        tree.push_str(
            "\n\n(note: the UI was still changing when captured — re-run get_app_state if an expected element is missing)",
        );
    }

    snapshots().lock().unwrap().insert(
        scope.clone(),
        pid,
        Snapshot {
            entries,
            elements,
            id_to_pos,
            pid: (pid > 0).then_some(pid),
            window_id,
            window_frame: region,
            anchor_trusted,
            view,
            raw_screenshot,
            clean_binding,
            app_label: label.clone(),
            bundle: bundle.clone(),
            visual_target,
        },
    );

    match image {
        Ok((image_url, _, _)) => Ok(ActionResult::State {
            screenshot: None,
            tree,
            image_url: Some(image_url),
        }),
        Err(e) => {
            tree.push_str(&format!(
                "\n\n(no screenshot: {e} — act by element_index from the tree above)"
            ));
            Ok(ActionResult::State {
                screenshot: None,
                tree,
                image_url: None,
            })
        }
    }
}
