//! RefetchableAXTree(金矿1):元素失效后**按特征自动重定位**,而不是直接报错。
//!
//! 用户操作后窗口重绘、动画过渡、列表重灌时,AX 元素的底层 ref 会失效
//! (`kAXErrorInvalidUIElement`)。此前 wai 只能告诉模型「element id 已失效,请重新
//! get_app_state」——多一轮往返、多一次全树 dump。Codex Computer Use 的做法
//! (`Element was invalidated, looking up equivalent`)是静默重寻等价元素:按记录的
//! 搜索特征(AXIdentifier > role+title/label > role+位置)在当前 key window 里重新
//! 找到同一个控件,更新 ref 后继续执行,找不到才报错。
//!
//! 本模块自带一套最小 AX FFI(与 computer.rs 的声明重复是有意的:模块自洽,不必把
//! 3000+ 行主文件里的 helper 拆出来牵动全局)。匹配语义与 `walk()` 建立 criteria 时
//! **逐字段对齐**(同样的 truncate、同样的 title/label 取法),否则评分永远对不上。
//!
//! 评分规则(纯函数,见 `score`,带单测):role 必须相等;identifier 相等 +100、
//! title 相等 +50、label 相等 +30、距原位置 ≤4pt +25 / ≤40pt +20 / ≤150pt +10、
//! 同深度 +5。有强特征(identifier/title/label 非空)时必须至少命中一个强特征;
//! 全弱特征(无名图标按钮)时要求位置 ≤40pt——宁可报错,不可张冠李戴。

use core_foundation::base::TCFType;
use core_foundation::string::CFString;
use core_foundation_sys::array::CFArrayGetCount;
use core_foundation_sys::array::CFArrayGetValueAtIndex;
use core_foundation_sys::array::CFArrayRef;
use core_foundation_sys::base::CFRelease;
use core_foundation_sys::base::CFRetain;
use core_foundation_sys::base::CFTypeRef;
use core_foundation_sys::string::CFStringRef;
use core_graphics::geometry::CGPoint;
use core_graphics::geometry::CGSize;
use std::os::raw::c_void;

type AxRef = *const c_void;
type AxError = i32;

const AX_VALUE_CGPOINT: u32 = 1;
const AX_VALUE_CGSIZE: u32 = 2;

/// 重寻 walk 的安全上限(与主 walk 的 MAX_INDEXED_ELEMENTS/MAX_DEPTH 同数量级)。
const MAX_NODES: usize = 2000;
const MAX_DEPTH: usize = 40;

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXUIElementCreateApplication(pid: i32) -> AxRef;
    fn AXUIElementCopyAttributeValue(
        element: AxRef,
        attribute: CFStringRef,
        value: *mut CFTypeRef,
    ) -> AxError;
    fn AXValueGetValue(value: AxRef, the_type: u32, value_ptr: *mut c_void) -> u8;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFGetTypeID(cf: CFTypeRef) -> usize;
    fn CFStringGetTypeID() -> usize;
}

// MARK: - 最小 CF/AX helpers(语义与 computer.rs 对齐)

unsafe fn copy_attr(el: AxRef, attr: &str) -> Option<CFTypeRef> {
    let key = CFString::new(attr);
    let mut out: CFTypeRef = std::ptr::null();
    let err = unsafe { AXUIElementCopyAttributeValue(el, key.as_concrete_TypeRef(), &mut out) };
    if err == 0 && !out.is_null() {
        Some(out)
    } else {
        None
    }
}

unsafe fn copy_str_attr(el: AxRef, attr: &str) -> Option<String> {
    let p = unsafe { copy_attr(el, attr) }?;
    if unsafe { CFGetTypeID(p) } != unsafe { CFStringGetTypeID() } {
        unsafe { CFRelease(p) };
        return None;
    }
    let s = unsafe { CFString::wrap_under_create_rule(p as CFStringRef) };
    let out = s.to_string();
    if out.is_empty() { None } else { Some(out) }
}

unsafe fn center_of(el: AxRef) -> Option<(f64, f64)> {
    let p = unsafe { copy_attr(el, "AXPosition") }?;
    let mut pt = CGPoint { x: 0.0, y: 0.0 };
    let ok_p =
        unsafe { AXValueGetValue(p, AX_VALUE_CGPOINT, &mut pt as *mut CGPoint as *mut c_void) };
    unsafe { CFRelease(p) };
    let s = unsafe { copy_attr(el, "AXSize") }?;
    let mut sz = CGSize {
        width: 0.0,
        height: 0.0,
    };
    let ok_s =
        unsafe { AXValueGetValue(s, AX_VALUE_CGSIZE, &mut sz as *mut CGSize as *mut c_void) };
    unsafe { CFRelease(s) };
    if ok_p != 0 && ok_s != 0 && sz.width > 0.0 && sz.height > 0.0 {
        Some((pt.x + sz.width / 2.0, pt.y + sz.height / 2.0))
    } else {
        None
    }
}

/// 子元素(每个 +1 retained,由调用方释放)。
unsafe fn children(el: AxRef) -> Vec<AxRef> {
    let mut out = Vec::new();
    if let Some(arr) = unsafe { copy_attr(el, "AXChildren") } {
        let a = arr as CFArrayRef;
        let n = unsafe { CFArrayGetCount(a) };
        for i in 0..n {
            let child = unsafe { CFArrayGetValueAtIndex(a, i) } as AxRef;
            if !child.is_null() {
                unsafe { CFRetain(child as CFTypeRef) };
                out.push(child);
            }
        }
        unsafe { CFRelease(arr) };
    }
    out
}

/// 与 computer.rs 的 key_window 同语义:AXFocusedWindow > AXMainWindow > AXWindows[0]。
/// 返回 +1 retained。
unsafe fn key_window(app: AxRef) -> Option<AxRef> {
    if let Some(w) = unsafe { copy_attr(app, "AXFocusedWindow") } {
        return Some(w as AxRef);
    }
    if let Some(w) = unsafe { copy_attr(app, "AXMainWindow") } {
        return Some(w as AxRef);
    }
    if let Some(arr) = unsafe { copy_attr(app, "AXWindows") } {
        let a = arr as CFArrayRef;
        let first = if unsafe { CFArrayGetCount(a) } > 0 {
            let p = unsafe { CFArrayGetValueAtIndex(a, 0) } as AxRef;
            if p.is_null() {
                None
            } else {
                unsafe { CFRetain(p as CFTypeRef) };
                Some(p)
            }
        } else {
            None
        };
        unsafe { CFRelease(arr) };
        return first;
    }
    None
}

fn truncate(s: &str, max: usize) -> String {
    let s = s.replace('\n', " ");
    if s.chars().count() <= max {
        s
    } else {
        let cut: String = s.chars().take(max).collect();
        format!("{cut}…")
    }
}

/// 与 computer.rs `element_title` 对齐:AXTitle 否则 AXDescription,截 80。
unsafe fn cand_title(el: AxRef) -> String {
    if let Some(t) = unsafe { copy_str_attr(el, "AXTitle") } {
        return truncate(&t, 80);
    }
    if let Some(d) = unsafe { copy_str_attr(el, "AXDescription") } {
        return truncate(&d, 80);
    }
    String::new()
}

/// 与 computer.rs `element_label` 对齐:AXTitle + "=AXValue",两者皆空取 AXDescription。
unsafe fn cand_label(el: AxRef) -> String {
    let mut parts: Vec<String> = Vec::new();
    if let Some(t) = unsafe { copy_str_attr(el, "AXTitle") } {
        parts.push(truncate(&t, 80));
    }
    if let Some(v) = unsafe { copy_str_attr(el, "AXValue") } {
        parts.push(format!("={}", truncate(&v, 80)));
    }
    if parts.is_empty()
        && let Some(d) = unsafe { copy_str_attr(el, "AXDescription") }
    {
        parts.push(truncate(&d, 80));
    }
    parts.join(" ")
}

// MARK: - 评分(纯逻辑,可单测)

/// 失效元素的搜索特征,取自快照里的 `ElementInfo`(get_app_state 时记录的「它曾是什么」)。
pub(crate) struct Criteria {
    pub(crate) role: String,
    /// AXIdentifier(walk 时截 60)。最强特征:开发者显式赋的稳定 id。
    pub(crate) identifier: Option<String>,
    /// 结构性标题(不含 value)。
    pub(crate) title: String,
    /// title+value 组合标签(value 可能已变,所以权重低于 title)。
    pub(crate) label: String,
    pub(crate) center: Option<(f64, f64)>,
    pub(crate) depth: usize,
}

impl Criteria {
    /// 是否存在任何强文本特征。全弱(无名图标按钮)时重寻只能靠位置,标准从严。
    fn has_strong(&self) -> bool {
        self.identifier.as_deref().is_some_and(|s| !s.is_empty())
            || !self.title.is_empty()
            || !self.label.is_empty()
    }
}

/// 候选元素的同构特征(从当前树上的活元素提取)。
pub(crate) struct Candidate {
    pub(crate) role: String,
    pub(crate) identifier: Option<String>,
    pub(crate) title: String,
    pub(crate) label: String,
    pub(crate) center: Option<(f64, f64)>,
    pub(crate) depth: usize,
}

/// 评分。`None` = 不可接受(role 不符 / 强特征全失配 / 弱特征但位置对不上)。
pub(crate) fn score(c: &Criteria, cand: &Candidate) -> Option<u32> {
    if c.role != cand.role {
        return None;
    }
    let mut s: u32 = 0;
    let mut strong_hit = false;
    if let (Some(a), Some(b)) = (c.identifier.as_deref(), cand.identifier.as_deref())
        && !a.is_empty()
        && a == b
    {
        s += 100;
        strong_hit = true;
    }
    if !c.title.is_empty() && c.title == cand.title {
        s += 50;
        strong_hit = true;
    }
    if !c.label.is_empty() && c.label == cand.label {
        s += 30;
        strong_hit = true;
    }
    let dist = match (c.center, cand.center) {
        (Some((ax, ay)), Some((bx, by))) => Some(((ax - bx).powi(2) + (ay - by).powi(2)).sqrt()),
        _ => None,
    };
    match dist {
        Some(d) if d <= 4.0 => s += 25,
        Some(d) if d <= 40.0 => s += 20,
        Some(d) if d <= 150.0 => s += 10,
        _ => {}
    }
    if c.depth == cand.depth {
        s += 5;
    }
    if c.has_strong() {
        // 有强特征可比 → 必须至少命中一个,否则宁可失败也不点别的东西。
        strong_hit.then_some(s)
    } else {
        // 全弱特征 → 只接受「同 role 且几乎原地」的候选。
        matches!(dist, Some(d) if d <= 40.0).then_some(s)
    }
}

// MARK: - 对外入口

/// 元素 ref 是否仍然有效:读一个最轻量的属性(AXRole),失败(典型
/// `kAXErrorInvalidUIElement`)即视为失效。误判方向保守——偶发读取失败只会多走
/// 一次重寻,重寻按特征仍会找回同一元素。
pub(crate) unsafe fn is_alive(el: AxRef) -> bool {
    let key = CFString::new("AXRole");
    let mut out: CFTypeRef = std::ptr::null();
    let err = unsafe { AXUIElementCopyAttributeValue(el, key.as_concrete_TypeRef(), &mut out) };
    if !out.is_null() {
        unsafe { CFRelease(out) };
    }
    err == 0
}

/// 重寻结果:等价元素(+1 retained,调用方负责管理)与其当前中心点。
pub(crate) struct Hit {
    pub(crate) el: AxRef,
    pub(crate) center: Option<(f64, f64)>,
    pub(crate) score: u32,
}

/// 在 `pid` 的 key window 里按特征重寻等价元素。DFS 全窗口、取最高分;同分取先遍历到
/// 的(树序更靠前的通常是同一位置的重建元素)。
pub(crate) unsafe fn refetch_in_app(pid: i32, criteria: &Criteria) -> Option<Hit> {
    if pid <= 0 {
        return None;
    }
    let app = unsafe { AXUIElementCreateApplication(pid) };
    if app.is_null() {
        return None;
    }
    let win = unsafe { key_window(app) };
    unsafe { CFRelease(app as CFTypeRef) };
    let win = win?;

    let mut best: Option<Hit> = None;
    let mut visited = 0usize;
    // 栈元素持 +1 retained;逐个弹出处理后释放。
    let mut stack: Vec<(AxRef, usize)> = vec![(win, 0)];
    while let Some((el, depth)) = stack.pop() {
        visited += 1;
        if visited <= MAX_NODES && depth < MAX_DEPTH {
            // 先比 role(一次 AX 调用),不符就不再读其余特征——重寻成本主要在这里省。
            if unsafe { copy_str_attr(el, "AXRole") }.as_deref() == Some(criteria.role.as_str()) {
                let cand = Candidate {
                    role: criteria.role.clone(),
                    identifier: unsafe { copy_str_attr(el, "AXIdentifier") }
                        .map(|i| truncate(&i, 60)),
                    title: unsafe { cand_title(el) },
                    label: unsafe { cand_label(el) },
                    center: unsafe { center_of(el) },
                    depth,
                };
                if let Some(s) = score(criteria, &cand)
                    && best.as_ref().is_none_or(|b| s > b.score)
                {
                    if let Some(old) = best.take() {
                        unsafe { CFRelease(old.el as CFTypeRef) };
                    }
                    unsafe { CFRetain(el as CFTypeRef) };
                    best = Some(Hit {
                        el,
                        center: cand.center,
                        score: s,
                    });
                }
            }
            for k in unsafe { children(el) } {
                stack.push((k, depth + 1));
            }
        }
        unsafe { CFRelease(el as CFTypeRef) };
    }
    best
}

#[cfg(test)]
mod tests {
    use super::Candidate;
    use super::Criteria;
    use super::score;

    fn crit(identifier: Option<&str>, title: &str, label: &str) -> Criteria {
        Criteria {
            role: "AXButton".to_string(),
            identifier: identifier.map(|s| s.to_string()),
            title: title.to_string(),
            label: label.to_string(),
            center: Some((100.0, 100.0)),
            depth: 3,
        }
    }

    fn cand(identifier: Option<&str>, title: &str, label: &str, center: (f64, f64)) -> Candidate {
        Candidate {
            role: "AXButton".to_string(),
            identifier: identifier.map(|s| s.to_string()),
            title: title.to_string(),
            label: label.to_string(),
            center: Some(center),
            depth: 3,
        }
    }

    #[test]
    fn role_mismatch_is_rejected() {
        let c = crit(Some("play"), "播放", "播放");
        let mut k = cand(Some("play"), "播放", "播放", (100.0, 100.0));
        k.role = "AXRow".to_string();
        assert_eq!(score(&c, &k), None);
    }

    #[test]
    fn identifier_match_wins_over_moved_position() {
        let c = crit(Some("play"), "播放", "播放");
        // 元素移位了 300pt,但 identifier+title 都对 → 仍接受。
        let k = cand(Some("play"), "播放", "播放", (400.0, 100.0));
        assert!(score(&c, &k).unwrap() >= 150);
    }

    #[test]
    fn strong_criteria_requires_strong_hit() {
        let c = crit(Some("play"), "播放", "播放");
        // 同 role 同位置但所有文本特征都不同 → 拒绝(不点别的按钮)。
        let k = cand(Some("pause"), "暂停", "暂停", (100.0, 100.0));
        assert_eq!(score(&c, &k), None);
    }

    #[test]
    fn weak_criteria_accepts_only_near_position() {
        let c = Criteria {
            role: "AXButton".to_string(),
            identifier: None,
            title: String::new(),
            label: String::new(),
            center: Some((100.0, 100.0)),
            depth: 3,
        };
        let near = cand(None, "", "", (110.0, 100.0));
        let far = cand(None, "", "", (300.0, 100.0));
        assert!(score(&c, &near).is_some());
        assert_eq!(score(&c, &far), None);
    }

    #[test]
    fn closer_candidate_scores_higher() {
        let c = crit(None, "播放", "播放");
        let exact = cand(None, "播放", "播放", (100.0, 100.0));
        let nearby = cand(None, "播放", "播放", (130.0, 100.0));
        assert!(score(&c, &exact).unwrap() > score(&c, &nearby).unwrap());
    }

    #[test]
    fn value_change_still_matches_via_title() {
        // label 含 value(如滑杆值变了),title 不变 → 仍应找回。
        let c = crit(None, "音量", "音量 =0.5");
        let k = cand(None, "音量", "音量 =0.8", (100.0, 100.0));
        assert!(score(&c, &k).is_some());
    }
}
