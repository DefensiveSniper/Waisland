use serde::Serialize;

pub(crate) const MAX_INDEXED_ELEMENTS: usize = 900;
pub(crate) const DEFAULT_VISIBLE_ELEMENTS: usize = 180;
const DEFAULT_SEARCH_LIMIT: usize = 40;
const MAX_SEARCH_LIMIT: usize = 80;

/// 截图像素与屏幕点之间的线性映射(窗口区域 + 截图尺寸)。
/// 模型的 x/y 按截图像素给出,elements 的 center 也必须换算到同一坐标系。
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct PixelMap {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
    pub img_w: f64,
    pub img_h: f64,
}

impl PixelMap {
    fn scale(&self) -> (f64, f64) {
        let sx = if self.img_w > 0.0 {
            self.w / self.img_w
        } else {
            1.0
        };
        let sy = if self.img_h > 0.0 {
            self.h / self.img_h
        } else {
            1.0
        };
        (sx, sy)
    }

    /// 截图像素 → 屏幕点。
    pub(crate) fn to_screen(&self, px: f64, py: f64) -> (f64, f64) {
        let (sx, sy) = self.scale();
        (self.x + px * sx, self.y + py * sy)
    }

    /// 屏幕点 → 截图像素(`to_screen` 的逆);区域外的点照常线性外推,回代仍落回原点。
    pub(crate) fn to_image(&self, sx: f64, sy: f64) -> (f64, f64) {
        let (kx, ky) = self.scale();
        let kx = if kx != 0.0 { kx } else { 1.0 };
        let ky = if ky != 0.0 { ky } else { 1.0 };
        ((sx - self.x) / kx, (sy - self.y) / ky)
    }
}

/// 有截图时将元素中心换算为截图像素；没有截图时保留屏幕几何，仅供读取。
pub(crate) fn model_center(center: (f64, f64), map: Option<&PixelMap>) -> (f64, f64) {
    match map {
        Some(m) => m.to_image(center.0, center.1),
        None => center,
    }
}

#[derive(Clone)]
pub(crate) struct ElementInfo {
    /// Stable, model-facing element id (assigned in `tree_diff` from `key`; the
    /// raw walk position is only a temporary value until then).
    pub index: usize,
    pub depth: usize,
    pub role: String,
    pub label: String,
    pub identifier: Option<String>,
    pub actions: Vec<String>,
    pub disabled: bool,
    pub selected: bool,
    pub editable: bool,
    pub center: Option<(f64, f64)>,
    pub mark: bool,
    pub source: ElementSource,
    /// Structural fingerprint (role + identifier + title + depth), independent of
    /// volatile value text, used by `tree_diff` to assign a stable `index` across
    /// turns. Not serialized into the model-facing snapshot.
    pub key: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum ElementSource {
    Ax,
    Vision,
}

#[derive(Serialize)]
struct CompactElement<'a> {
    i: usize,
    d: usize,
    role: &'a str,
    #[serde(skip_serializing_if = "str::is_empty")]
    label: &'a str,
    /// AXValue 拆出的独立字段;文本树里的 `label =value` 拼接约定不进结构化层。
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<&'a str>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    actions: Vec<&'a str>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    state: Vec<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    center: Option<[i64; 2]>,
    source: ElementSource,
}

/// 按 `element_label` 的拼接约定(`title =value`)把复合 label 拆回 (纯 label, value)。
fn split_label_value(label: &str) -> (&str, Option<&str>) {
    if let Some(value) = label.strip_prefix('=') {
        return ("", Some(value));
    }
    if let Some(pos) = label.find(" =") {
        return (&label[..pos], Some(&label[pos + 2..]));
    }
    (label, None)
}

/// Renders a compact human-readable AX tree plus a small structured index.
pub(crate) fn render_app_state(
    label: &str,
    elements: &[ElementInfo],
    indexed_limit_hit: bool,
    map: Option<&PixelMap>,
) -> String {
    if elements.is_empty() {
        return format!("App: {label}\n(no accessible elements found)");
    }

    let shown = elements.len().min(DEFAULT_VISIBLE_ELEMENTS);
    let hidden = elements.len().saturating_sub(shown);
    let mut out = format!(
        "App: {label} — {} indexed elements (showing {shown}). Act silently in the background by element_index.\n",
        elements.len()
    );
    if hidden > 0 || indexed_limit_hit {
        out.push_str(&format!(
            "Context budget: compact view hides {hidden} indexed element(s){}; use find_elements(query) or inspect_element(element_index) instead of guessing.\n",
            if indexed_limit_hit {
                format!(" and stopped indexing at {MAX_INDEXED_ELEMENTS}")
            } else {
                String::new()
            }
        ));
    }

    let lines = elements
        .iter()
        .take(shown)
        .map(render_tree_line)
        .collect::<Vec<_>>()
        .join("\n");
    out.push_str(&lines);
    out.push_str("\n\n<elements_json compact=\"true\" fields=\"i=index,d=depth,role,label,value,id,actions,state,center,source\" ");
    out.push_str(&format!(
        "shown=\"{shown}\" total=\"{}\">\n",
        elements.len()
    ));
    out.push_str(&render_elements_json(&elements[..shown], map));
    out.push_str("\n</elements_json>");
    out
}

/// Searches the full indexed AX snapshot without sending every element every turn.
pub(crate) fn find_elements(
    elements: &[ElementInfo],
    query: &str,
    limit: Option<usize>,
    map: Option<&PixelMap>,
) -> String {
    let query = query.trim();
    if query.is_empty() {
        return "find_elements requires a non-empty `query`".to_string();
    }
    let terms = query
        .to_lowercase()
        .split_whitespace()
        .map(str::to_string)
        .collect::<Vec<_>>();
    let limit = limit
        .unwrap_or(DEFAULT_SEARCH_LIMIT)
        .clamp(1, MAX_SEARCH_LIMIT);
    let matches = elements
        .iter()
        .filter(|element| matches_terms(element, &terms))
        .take(limit)
        .cloned()
        .collect::<Vec<_>>();
    if matches.is_empty() {
        return format!(
            "No indexed elements matched `{query}` across {} elements. Try a shorter query or use zoom on the screenshot.",
            elements.len()
        );
    }
    format!(
        "Matched {} element(s) for `{query}` across {} indexed elements:\n{}\n\n<elements_json compact=\"true\" total=\"{}\">\n{}\n</elements_json>",
        matches.len(),
        elements.len(),
        matches
            .iter()
            .map(render_tree_line)
            .collect::<Vec<_>>()
            .join("\n"),
        matches.len(),
        render_elements_json(&matches, map)
    )
}

/// Renders one indexed element with nearby context from the full AX snapshot.
/// `index` is the element's stable id, not its position in the snapshot.
pub(crate) fn inspect_element(
    elements: &[ElementInfo],
    index: usize,
    map: Option<&PixelMap>,
) -> String {
    let Some(pos) = elements.iter().position(|e| e.index == index) else {
        return format!(
            "element id {index} is no longer valid — call get_app_state again to get current element ids ({} indexed)",
            elements.len()
        );
    };
    let element = &elements[pos];
    let first = pos.saturating_sub(5);
    let last = (pos + 6).min(elements.len());
    let nearby = elements[first..last]
        .iter()
        .map(render_tree_line)
        .collect::<Vec<_>>()
        .join("\n");
    format!(
        "Element {index} details:\n{}\n\nNearby indexed elements:\n{}\n\n<elements_json compact=\"true\" total=\"1\">\n{}\n</elements_json>",
        render_detail(element, map),
        nearby,
        render_elements_json(std::slice::from_ref(element), map)
    )
}

/// Renders one element in the same visual style as the compact AX tree.
pub(crate) fn render_tree_line(element: &ElementInfo) -> String {
    let role = element.role.strip_prefix("AX").unwrap_or(&element.role);
    let mut flags = String::new();
    if element.disabled {
        flags.push_str(" (disabled)");
    }
    if element.selected {
        flags.push_str(" (selected)");
    }
    if element.editable {
        flags.push_str(" (editable)");
    }
    let id = element
        .identifier
        .as_ref()
        .map(|identifier| format!(" id:{identifier}"))
        .unwrap_or_default();
    let extra = element
        .actions
        .iter()
        .filter(|action| action.as_str() != "AXPress")
        .cloned()
        .collect::<Vec<_>>();
    let actions = if extra.is_empty() {
        String::new()
    } else {
        format!(" actions:[{}]", extra.join(","))
    };
    format!(
        "{}[{}] {role} {}{flags}{id}{actions}",
        "  ".repeat(element.depth.min(12)),
        element.index,
        element.label
    )
}

/// Converts full element metadata into a compact JSON block for model parsing.
pub(crate) fn render_elements_json(elements: &[ElementInfo], map: Option<&PixelMap>) -> String {
    let compact = elements
        .iter()
        .map(|element| CompactElement::new(element, map))
        .collect::<Vec<_>>();
    serde_json::to_string(&compact).unwrap_or_else(|_| "[]".to_string())
}

/// Builds a detailed single-element description for inspect_element.
fn render_detail(element: &ElementInfo, map: Option<&PixelMap>) -> String {
    let mut lines = vec![render_tree_line(element)];
    if let Some(center) = element.center {
        let (x, y) = model_center(center, map);
        lines.push(format!(
            "center: ({x:.0}, {y:.0}) — same coordinate space as x/y"
        ));
    }
    if element.actions.is_empty() {
        lines.push("actions: []".to_string());
    } else {
        lines.push(format!("actions: [{}]", element.actions.join(",")));
    }
    lines.push(format!(
        "state: disabled={}, selected={}, editable={}, marked={}",
        element.disabled, element.selected, element.editable, element.mark
    ));
    lines.join("\n")
}

/// Checks whether every query term appears in an element's searchable text.
fn matches_terms(element: &ElementInfo, terms: &[String]) -> bool {
    let haystack = format!(
        "{} {} {} {} {} {} {}",
        element.role,
        element.label,
        element.identifier.as_deref().unwrap_or(""),
        element.actions.join(" "),
        if element.disabled { "disabled" } else { "" },
        if element.selected { "selected" } else { "" },
        if element.editable { "editable" } else { "" }
    )
    .to_lowercase();
    terms.iter().all(|term| haystack.contains(term))
}

impl<'a> CompactElement<'a> {
    /// Converts full element metadata into a compact serialized representation.
    fn new(element: &'a ElementInfo, map: Option<&PixelMap>) -> Self {
        let mut state = Vec::new();
        if element.disabled {
            state.push("disabled");
        }
        if element.selected {
            state.push("selected");
        }
        if element.editable {
            state.push("editable");
        }
        let center = element.center.map(|c| {
            let (x, y) = model_center(c, map);
            [x.round() as i64, y.round() as i64]
        });
        let (label, value) = match element.source {
            ElementSource::Ax => split_label_value(&element.label),
            ElementSource::Vision => (element.label.as_str(), None),
        };
        Self {
            i: element.index,
            d: element.depth,
            role: element.role.strip_prefix("AX").unwrap_or(&element.role),
            label,
            value,
            id: element.identifier.as_deref(),
            actions: element.actions.iter().map(String::as_str).collect(),
            state,
            center,
            source: element.source,
        }
    }
}

/// 屏幕点上的元素边框 (x, y, w, h),左上原点。
pub(crate) type Frame = (f64, f64, f64, f64);

/// 在快照里按几何命中:包含该点的元素中取面积最小的,同面积取更靠后(更深)的。
/// 输入与 `elements` 同下标;返回下标。
pub(crate) fn hit_test(frames: &[Option<Frame>], x: f64, y: f64) -> Option<usize> {
    let mut best: Option<(usize, f64)> = None;
    for (pos, frame) in frames.iter().enumerate() {
        let Some((fx, fy, fw, fh)) = *frame else {
            continue;
        };
        if fw <= 0.0 || fh <= 0.0 || x < fx || y < fy || x > fx + fw || y > fy + fh {
            continue;
        }
        let area = fw * fh;
        if best.is_none_or(|(_, a)| area <= a) {
            best = Some((pos, area));
        }
    }
    best.map(|(pos, _)| pos)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn element(index: usize, center: (f64, f64)) -> ElementInfo {
        ElementInfo {
            index,
            depth: 0,
            role: "AXButton".to_string(),
            label: "OK".to_string(),
            identifier: None,
            actions: vec!["AXPress".to_string()],
            disabled: false,
            selected: false,
            editable: false,
            center: Some(center),
            mark: true,
            source: ElementSource::Ax,
            key: "k".to_string(),
        }
    }

    #[test]
    fn visual_label_does_not_claim_ax_value() {
        let mut item = element(1, (20.0, 20.0));
        item.source = ElementSource::Vision;
        item.label = "price =10".into();
        let rendered = render_elements_json(&[item], None);
        let value: serde_json::Value = serde_json::from_str(&rendered).unwrap();
        assert_eq!(value[0]["label"], "price =10");
        assert_eq!(value[0]["source"], "vision");
        assert!(value[0].get("value").is_none());
    }

    fn retina_window() -> PixelMap {
        // 1400×900pt 的窗口截成 1100×707px。
        PixelMap {
            x: 351.0,
            y: 101.0,
            w: 1400.0,
            h: 900.0,
            img_w: 1100.0,
            img_h: 707.0,
        }
    }

    #[test]
    fn hit_test_prefers_the_smallest_containing_frame() {
        let frames = vec![
            Some((0.0, 0.0, 400.0, 300.0)), // 窗口级容器
            Some((10.0, 10.0, 100.0, 40.0)), // 按钮
            None,                            // 无位置的元素
            Some((20.0, 15.0, 30.0, 20.0)), // 按钮里的图标
        ];
        assert_eq!(super::hit_test(&frames, 25.0, 20.0), Some(3));
        assert_eq!(super::hit_test(&frames, 90.0, 30.0), Some(1));
        assert_eq!(super::hit_test(&frames, 300.0, 200.0), Some(0));
        assert_eq!(super::hit_test(&frames, 500.0, 500.0), None);
    }

    #[test]
    fn hit_test_breaks_area_ties_toward_the_later_element() {
        let frames = vec![Some((0.0, 0.0, 50.0, 50.0)), Some((0.0, 0.0, 50.0, 50.0))];
        assert_eq!(super::hit_test(&frames, 10.0, 10.0), Some(1));
    }

    #[test]
    fn to_image_inverts_to_screen() {
        let map = retina_window();
        for (px, py) in [(0.0, 0.0), (550.0, 353.5), (1100.0, 707.0), (-20.0, 900.0)] {
            let (sx, sy) = map.to_screen(px, py);
            let (bx, by) = map.to_image(sx, sy);
            assert!(
                (bx - px).abs() < 1e-9 && (by - py).abs() < 1e-9,
                "round trip ({px}, {py})"
            );
        }
    }

    #[test]
    fn elements_json_center_uses_the_same_space_as_xy() {
        let map = retina_window();
        let screen_center = map.to_screen(440.0, 200.0);
        let json = render_elements_json(&[element(7, screen_center)], Some(&map));
        assert!(json.contains("\"center\":[440,200]"), "{json}");
        // 回填 x/y 必须落回元素的屏幕中心。
        let back = map.to_screen(440.0, 200.0);
        assert!((back.0 - screen_center.0).abs() < 1e-6 && (back.1 - screen_center.1).abs() < 1e-6);
        // 没有截图时 x/y 按屏幕点解释,center 原样输出。
        let raw = render_elements_json(&[element(7, (900.0, 500.0))], None);
        assert!(raw.contains("\"center\":[900,500]"), "{raw}");
    }
}
