//! Cross-turn AX-tree memory: **stable element ids** + **incremental diffs**.
//!
//! `get_app_state` walks the key window fresh every call. On its own that means
//! (a) the model-facing `element_index` would be a raw walk position that shifts
//! whenever the tree changes shape, and (b) the entire compact tree is re-sent
//! every turn even when one button toggled. Both are wasteful and confusing.
//!
//! This module keeps a small per-`(session, thread, app-pid)` memory between
//! turns so that:
//!   * every element gets a **stable id** derived from its structural fingerprint
//!     — the same control keeps the same id across turns, a vanished control's id
//!     is retired (never silently reused), so the model can carry an id forward
//!     and gets a clear "no longer valid" instead of acting on the wrong thing;
//!   * after the first snapshot the tool emits only what **changed since the last
//!     `get_app_state`** (added / changed / removed), with a hard line budget that
//!     falls back to the full tree when the diff would be as large anyway.
//!
//! It is deliberately pure Rust (no AX FFI) so the diff logic is testable and the
//! macOS layer only has to supply `ElementInfo`s with a structural `key`.

use std::collections::BTreeMap;
use std::collections::HashMap;
use std::collections::HashSet;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;

use super::element_snapshot::DEFAULT_VISIBLE_ELEMENTS;
use super::element_snapshot::ElementInfo;
use super::element_snapshot::PixelMap;
use super::element_snapshot::render_app_state;
use super::element_snapshot::render_elements_json;
use super::element_snapshot::render_tree_line;

/// Cap on how many `(session, thread, pid)` buckets we retain. Each bucket is
/// tiny (≤900 short strings); 64 covers any realistic number of concurrently
/// driven apps, and the least-recently-used one is evicted past the cap.
const MAX_BUCKETS: usize = 64;

/// What one `(session, thread, app-pid)` remembers between turns.
#[derive(Default)]
struct TreeMemory {
    /// Structural fingerprint → stable id, rebuilt each turn from the *current*
    /// tree (so it stays bounded by the live element count) while preserving the
    /// id any surviving element already had.
    key_to_id: HashMap<String, usize>,
    /// Rendered tree line per stable id at the previous `get_app_state`, the basis
    /// for the diff.
    prev_lines: BTreeMap<usize, String>,
    /// False until the first snapshot — the first call always sends the full tree.
    seen: bool,
}

struct Registry {
    /// LRU recency counter (monotonic; `AtomicU64` so it survives without a clock).
    map: HashMap<(String, String, i32), (u64, TreeMemory)>,
    /// 线程级 id 源,同一线程内所有 app 共用:id 永不回退、跨 app 不撞号,
    /// 拿着别的 app 的下标只会找不到或被识别出归属,不会静默落到当前 app 的同号元素上。
    next_ids: HashMap<(String, String), usize>,
}

impl Registry {
    fn bucket(&mut self, session: &str, thread: &str, pid: i32) -> &mut TreeMemory {
        static TICK: AtomicU64 = AtomicU64::new(0);
        let tick = TICK.fetch_add(1, Ordering::Relaxed);
        let key = (session.to_string(), thread.to_string(), pid);
        if self.map.len() >= MAX_BUCKETS && !self.map.contains_key(&key) {
            if let Some(victim) = self
                .map
                .iter()
                .min_by_key(|(_, (recency, _))| *recency)
                .map(|(k, _)| k.clone())
            {
                self.map.remove(&victim);
            }
        }
        let entry = self
            .map
            .entry(key)
            .or_insert_with(|| (tick, TreeMemory::default()));
        entry.0 = tick;
        &mut entry.1
    }
}

fn registry() -> &'static Mutex<Registry> {
    static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();
    REGISTRY.get_or_init(|| {
        Mutex::new(Registry {
            map: HashMap::new(),
            next_ids: HashMap::new(),
        })
    })
}

/// 已注过操作手册的 `(session, thread, app)`。**故意不含 pid**:手册讲的是「这个应用
/// 怎么用」,与进程无关,而 app 冷启动/重启会换 pid(实测同一会话内时钟出现三个 pid),
/// 跟着 pid 走会让手册反复重注——正是这条去重要消灭的浪费。上限只为防无界增长,
/// 溢出整表清空,代价仅是每个 app 至多多注一次。
const MAX_MANUAL_KEYS: usize = 256;

fn manual_seen() -> &'static Mutex<HashSet<(String, String, String)>> {
    static SEEN: OnceLock<Mutex<HashSet<(String, String, String)>>> = OnceLock::new();
    SEEN.get_or_init(|| Mutex::new(HashSet::new()))
}

/// 本会话是否还没给这个 app 注过手册;返回 true 表示「本次该注」并就地消费掉这一次。
pub(crate) fn take_manual_slot(session: &str, thread: &str, app: &str) -> bool {
    let mut seen = manual_seen().lock().unwrap();
    if seen.len() >= MAX_MANUAL_KEYS {
        seen.clear();
    }
    seen.insert((session.to_string(), thread.to_string(), app.to_string()))
}

/// 一次 `assign_ids` 的产物:本轮与上一轮的渲染行,供稍后(截图坐标映射就绪后)渲染正文。
pub(crate) struct IdPlan {
    prev_lines: BTreeMap<usize, String>,
    cur_lines: BTreeMap<usize, String>,
    seen_before: bool,
}

/// Assigns stable ids in place and updates the per-app memory; returns the plan for
/// [`render_state`] plus the `stable id → walk position` map used to resolve actions.
pub(crate) fn assign_ids(
    session: &str,
    thread: &str,
    pid: i32,
    elements: &mut [ElementInfo],
) -> (IdPlan, HashMap<usize, usize>) {
    let mut guard = registry().lock().unwrap();
    let counter_key = (session.to_string(), thread.to_string());
    let mut next_id = guard.next_ids.get(&counter_key).copied().unwrap_or(0);

    // Assign a stable id to each element. Two elements with the same structural
    // key are disambiguated by an ordinal (their order among identical siblings),
    // so duplicate controls stay distinct and keep consistent ids across turns.
    let mut new_key_to_id: HashMap<String, usize> = HashMap::with_capacity(elements.len());
    let mut ordinal: HashMap<&str, usize> = HashMap::new();
    let mut id_to_pos: HashMap<usize, usize> = HashMap::with_capacity(elements.len());
    let mut full_keys: Vec<String> = Vec::with_capacity(elements.len());
    for element in elements.iter() {
        let n = ordinal.entry(element.key.as_str()).or_insert(0);
        let full_key = format!("{}#{}", element.key, *n);
        *n += 1;
        full_keys.push(full_key);
    }
    let mem = guard.bucket(session, thread, pid);
    for (pos, element) in elements.iter_mut().enumerate() {
        let full_key = std::mem::take(&mut full_keys[pos]);
        let id = match mem.key_to_id.get(&full_key) {
            Some(&id) => id,
            None => {
                let id = next_id;
                next_id += 1;
                id
            }
        };
        element.index = id;
        new_key_to_id.insert(full_key, id);
        id_to_pos.insert(id, pos);
    }

    let cur_lines: BTreeMap<usize, String> = elements
        .iter()
        .map(|e| (e.index, render_tree_line(e)))
        .collect();

    let plan = IdPlan {
        prev_lines: std::mem::replace(&mut mem.prev_lines, cur_lines.clone()),
        cur_lines,
        seen_before: mem.seen,
    };
    mem.key_to_id = new_key_to_id;
    mem.seen = true;
    guard.next_ids.insert(counter_key, next_id);

    (plan, id_to_pos)
}

/// Renders the tree text for a plan: full tree on first read, `disable_diff` or a large change,
/// otherwise a compact diff. `disable_diff` 只影响本次渲染,记忆已在 `assign_ids` 里更新。
pub(crate) fn render_state(
    label: &str,
    elements: &[ElementInfo],
    plan: &IdPlan,
    indexed_limit_hit: bool,
    disable_diff: bool,
    map: Option<&PixelMap>,
) -> String {
    if plan.seen_before && !disable_diff {
        render_diff(
            label,
            elements,
            &plan.prev_lines,
            &plan.cur_lines,
            indexed_limit_hit,
            map,
        )
    } else {
        render_app_state(label, elements, indexed_limit_hit, map)
    }
}

/// [`assign_ids`] + [`render_state`] in one step, for callers without a screenshot mapping.
#[cfg(test)]
pub(crate) fn assign_ids_and_render(
    session: &str,
    thread: &str,
    pid: i32,
    label: &str,
    elements: &mut [ElementInfo],
    indexed_limit_hit: bool,
    disable_diff: bool,
) -> (String, HashMap<usize, usize>) {
    let (plan, id_to_pos) = assign_ids(session, thread, pid, elements);
    let body = render_state(
        label,
        elements,
        &plan,
        indexed_limit_hit,
        disable_diff,
        None,
    );
    (body, id_to_pos)
}

/// 从线程级 id 源预留 `n` 个连续 id(视觉兜底元素用),返回首个 id。
pub(crate) fn reserve_ids(session: &str, thread: &str, n: usize) -> usize {
    let mut guard = registry().lock().unwrap();
    let next = guard
        .next_ids
        .entry((session.to_string(), thread.to_string()))
        .or_insert(0);
    let base = *next;
    *next += n;
    base
}

/// 已排序 id → 紧凑区间串(`3-57, 61, 70-92`)。id 按树序单调分配,关窗/切页会整块消失,
/// 逐条列会把一行撑成上百个数字并触发截断(截断=模型不知道哪些 id 已失效)。
fn compress_id_ranges(ids: &[usize]) -> String {
    let mut parts: Vec<String> = Vec::new();
    let mut i = 0;
    while i < ids.len() {
        let start = ids[i];
        let mut end = start;
        while i + 1 < ids.len() && ids[i + 1] == end + 1 {
            i += 1;
            end = ids[i];
        }
        parts.push(if start == end {
            start.to_string()
        } else {
            format!("{start}-{end}")
        });
        i += 1;
    }
    // 区间已经很省;仍设上限防病态碎片(每个 id 独立成段)撑爆这一行。
    const MAX_PARTS: usize = 40;
    if parts.len() > MAX_PARTS {
        let extra = parts.len() - MAX_PARTS;
        parts.truncate(MAX_PARTS);
        parts.push(format!("… (+{extra} more ranges)"));
    }
    parts.join(", ")
}

/// Renders only what changed since the previous snapshot, or falls back to the
/// full tree when the diff is empty (no change) or as large as a full render.
fn render_diff(
    label: &str,
    elements: &[ElementInfo],
    prev: &BTreeMap<usize, String>,
    cur: &BTreeMap<usize, String>,
    indexed_limit_hit: bool,
    map: Option<&PixelMap>,
) -> String {
    let mut added: HashSet<usize> = HashSet::new();
    let mut changed: HashSet<usize> = HashSet::new();
    for (id, line) in cur {
        match prev.get(id) {
            None => {
                added.insert(*id);
            }
            Some(prev_line) if prev_line != line => {
                changed.insert(*id);
            }
            Some(_) => {}
        }
    }
    let removed: Vec<usize> = prev.keys().filter(|id| !cur.contains_key(id)).copied().collect();

    if added.is_empty() && changed.is_empty() && removed.is_empty() {
        return format!(
            "App: {label} — {} indexed elements. No change in the accessibility tree since the last get_app_state. The UI may still have changed visually (web content, canvases and custom-drawn views often do not report AX changes) — check the screenshot before retrying, and do not repeat the same action blindly.",
            elements.len()
        );
    }

    // If as many elements were added/changed as a full compact view would show,
    // the diff saves nothing — send the full tree instead.
    let budget = elements.len().min(DEFAULT_VISIBLE_ELEMENTS);
    if added.len() + changed.len() > budget {
        return render_app_state(label, elements, indexed_limit_hit, map);
    }

    let mut out = format!(
        "App: {label} — {} indexed elements ({} added, {} changed, {} removed since the last get_app_state). Only changes are shown; unchanged elements are exactly as in the previous get_app_state. Use find_elements(query)/inspect_element(element_index) to re-fetch any element by id.\n",
        elements.len(),
        added.len(),
        changed.len(),
        removed.len(),
    );

    // Emit changed/added lines in tree (reading) order for legibility.
    for element in elements.iter() {
        if added.contains(&element.index) {
            out.push_str("+ ");
            out.push_str(&render_tree_line(element));
            out.push('\n');
        } else if changed.contains(&element.index) {
            out.push_str("~ ");
            out.push_str(&render_tree_line(element));
            out.push('\n');
        }
    }
    if !removed.is_empty() {
        let mut ids = removed.clone();
        ids.sort_unstable();
        out.push_str(&format!("- removed ids: [{}]\n", compress_id_ranges(&ids)));
    }

    // Structured JSON of just the added/changed elements, for reliable parsing.
    let touched: Vec<ElementInfo> = elements
        .iter()
        .filter(|e| added.contains(&e.index) || changed.contains(&e.index))
        .cloned()
        .collect();
    out.push_str(&format!(
        "\n<elements_json compact=\"true\" diff=\"true\" fields=\"i=index,d=depth,role,label,value,id,actions,state,center\" changed=\"{}\">\n",
        touched.len()
    ));
    out.push_str(&render_elements_json(&touched, map));
    out.push_str("\n</elements_json>");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk(key: &str, label: &str) -> ElementInfo {
        ElementInfo {
            source: super::super::element_snapshot::ElementSource::Ax,
            index: 0,
            depth: 0,
            role: "AXButton".to_string(),
            label: label.to_string(),
            identifier: None,
            actions: Vec::new(),
            disabled: false,
            selected: false,
            editable: false,
            center: None,
            mark: true,
            key: key.to_string(),
        }
    }

    #[test]
    fn first_call_is_full_tree_then_diffs() {
        // First read of an app → full tree, ids minted.
        let mut t1 = vec![mk("k1", "Play"), mk("k2", "Pause")];
        let (body1, map1) = assign_ids_and_render("s_a", "t", 1, "App", &mut t1, false, false);
        assert!(body1.contains("Play") && body1.contains("Pause"));
        assert!(!body1.contains("No change"));
        let id_play = t1[0].index;
        let id_pause = t1[1].index;
        assert_ne!(id_play, id_pause);
        assert_eq!(map1.get(&id_play), Some(&0));

        // Second read: same controls keep their ids; one value changed, one added.
        let mut t2 = vec![mk("k1", "Play"), mk("k2", "Resume"), mk("k3", "Stop")];
        let (body2, _) = assign_ids_and_render("s_a", "t", 1, "App", &mut t2, false, false);
        assert_eq!(t2[0].index, id_play, "stable id across turns");
        assert_eq!(t2[1].index, id_pause, "stable id even when label changed");
        assert_ne!(t2[2].index, id_play);
        assert_ne!(t2[2].index, id_pause);
        // Diff shows the changed + added lines, omits the unchanged "Play" line.
        assert!(body2.contains("~ ") && body2.contains("Resume"));
        assert!(body2.contains("+ ") && body2.contains("Stop"));
        assert!(!body2.contains("Play"), "unchanged element omitted from diff");
        assert!(body2.contains("1 added, 1 changed, 0 removed"));
    }

    #[test]
    fn no_change_is_reported() {
        let mut a = vec![mk("k1", "On")];
        assign_ids_and_render("s_b", "t", 1, "App", &mut a, false, false);
        let mut b = vec![mk("k1", "On")];
        let (body, _) = assign_ids_and_render("s_b", "t", 1, "App", &mut b, false, false);
        assert!(body.contains("No change"));
    }

    #[test]
    fn disable_diff_forces_full_tree_without_losing_the_baseline() {
        let mut a = vec![mk("k1", "On"), mk("k2", "Off")];
        assign_ids_and_render("s_f", "t", 1, "App", &mut a, false, false);
        // 强制全树:即使无变化也不该回「No change」,而是把两个元素都重发。
        let mut b = vec![mk("k1", "On"), mk("k2", "Off")];
        let (full, _) = assign_ids_and_render("s_f", "t", 1, "App", &mut b, false, true);
        assert!(!full.contains("No change"));
        assert!(full.contains("On") && full.contains("Off"));
        // 基线仍被更新过:下一轮回到 diff 模式,只报这次真正变的那一条。
        let mut c = vec![mk("k1", "On"), mk("k2", "Changed")];
        let (diff, _) = assign_ids_and_render("s_f", "t", 1, "App", &mut c, false, false);
        assert!(diff.contains("0 added, 1 changed, 0 removed"));
    }

    #[test]
    fn manual_slot_is_per_app_not_per_process() {
        assert!(take_manual_slot("s_g", "t", "clock"), "首读该注手册");
        assert!(!take_manual_slot("s_g", "t", "clock"), "同 app 后续不再注");
        // 关键回归:app 冷启动/重启换了 pid 也不该重注——键里根本没有 pid。
        assert!(!take_manual_slot("s_g", "t", "clock"), "换 pid 同 app 仍不重注");
        assert!(take_manual_slot("s_g", "t", "notion"), "换 app 要注");
        assert!(take_manual_slot("s_h", "t", "clock"), "换会话要注");
    }

    #[test]
    fn removed_element_is_listed_and_id_retired() {
        let mut a = vec![mk("k1", "Keep"), mk("k2", "Gone")];
        assign_ids_and_render("s_c", "t", 1, "App", &mut a, false, false);
        let gone_id = a[1].index;
        let mut b = vec![mk("k1", "Keep")];
        let (body, map) = assign_ids_and_render("s_c", "t", 1, "App", &mut b, false, false);
        assert!(body.contains("- removed ids"));
        assert!(body.contains(&gone_id.to_string()));
        // The retired id must not resolve to a live element anymore.
        assert!(!map.contains_key(&gone_id));
    }

    #[test]
    fn removed_ids_are_compressed_into_ranges() {
        assert_eq!(compress_id_ranges(&[]), "");
        assert_eq!(compress_id_ranges(&[7]), "7");
        assert_eq!(compress_id_ranges(&[3, 4, 5, 9, 11, 12]), "3-5, 9, 11-12");
        // 关窗那种整块消失:一行装下全部,不再触发截断。
        let block: Vec<usize> = (10..=400).collect();
        assert_eq!(compress_id_ranges(&block), "10-400");
        // 病态碎片仍要有上限。
        let scattered: Vec<usize> = (0..200).map(|i| i * 2).collect();
        let s = compress_id_ranges(&scattered);
        assert!(s.contains("more ranges"), "碎片过多应截断: {s}");
    }

    #[test]
    fn duplicate_keys_get_distinct_stable_ids() {
        // Two identical controls (same structural key) must stay distinguishable.
        let mut a = vec![mk("dup", "A"), mk("dup", "A")];
        assign_ids_and_render("s_d", "t", 1, "App", &mut a, false, false);
        assert_ne!(a[0].index, a[1].index);
        let (first, second) = (a[0].index, a[1].index);
        let mut b = vec![mk("dup", "A"), mk("dup", "A")];
        assign_ids_and_render("s_d", "t", 1, "App", &mut b, false, false);
        assert_eq!(b[0].index, first, "ordinal keeps duplicate ids stable");
        assert_eq!(b[1].index, second);
    }

    #[test]
    fn distinct_pids_do_not_share_ids() {
        // Same session/thread, different app pid → separate diff memories, one id source.
        let mut a = vec![mk("k1", "X"), mk("k2", "Y")];
        assign_ids_and_render("s_e", "t", 1, "App1", &mut a, false, false);
        let mut b = vec![mk("k1", "X"), mk("k2", "Y")];
        let (body_b, _) = assign_ids_and_render("s_e", "t", 2, "App2", &mut b, false, false);
        // pid 2 is a first read → full tree, not a diff against pid 1.
        assert!(!body_b.contains("No change"));
        assert!(body_b.contains('X'));
        // 同构的两个 app 也不能撞号:拿 A 的下标去当前是 B 的快照里找不到,而不是点到 B 的同号元素。
        for ea in &a {
            assert!(
                b.iter().all(|eb| eb.index != ea.index),
                "id {} reused across apps",
                ea.index
            );
        }
        // 各自再读一次,id 保持稳定。
        let mut a2 = vec![mk("k1", "X"), mk("k2", "Y")];
        assign_ids_and_render("s_e", "t", 1, "App1", &mut a2, false, false);
        assert_eq!(a2[0].index, a[0].index);
        assert_eq!(a2[1].index, a[1].index);
    }

    #[test]
    fn reserved_ids_never_collide_with_assigned_ids() {
        let mut a = vec![mk("k1", "X")];
        assign_ids_and_render("s_r", "t", 1, "App1", &mut a, false, false);
        let base = reserve_ids("s_r", "t", 3);
        assert!(base > a[0].index);
        let mut b = vec![mk("k9", "Z")];
        assign_ids_and_render("s_r", "t", 2, "App2", &mut b, false, false);
        assert!(
            !(base..base + 3).contains(&b[0].index),
            "reserved vision ids stay unique"
        );
        // 不同线程互不影响。
        assert_eq!(reserve_ids("s_r", "other-thread", 1), 0);
    }

    #[test]
    fn no_change_does_not_claim_the_ui_is_unchanged() {
        let mut a = vec![mk("k1", "On")];
        assign_ids_and_render("s_nc", "t", 1, "App", &mut a, false, false);
        let mut b = vec![mk("k1", "On")];
        let (body, _) = assign_ids_and_render("s_nc", "t", 1, "App", &mut b, false, false);
        assert!(body.contains("check the screenshot"));
        assert!(!body.contains("produced no visible"));
    }
}
