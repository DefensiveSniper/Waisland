use super::*;

pub(super) fn do_click(scope: &ComputerScope, args: &ComputerArgs) -> Result<String, String> {
    let count = args.click_count.unwrap_or(1).max(1);
    let button = args.mouse_button.as_deref().unwrap_or("left");
    let pid = target_pid(scope)?;
    let (flags, hold_ms) = pointer_extras(args)?;
    let ax_first = hold_ms.is_none() && args.modifiers.as_deref().is_none_or(str::is_empty);

    if ax_first && button == "left" && count == 1 {
        match args.element_index.as_ref().and_then(|i| i.to_usize()) {
            Some(idx) => {
                let method = with_entry(scope, idx, |e| {
                    if e.ax.0.is_null() {
                        None
                    } else {
                        unsafe { ax_activate(e.ax.0) }
                    }
                })?;
                if let Some(m) = method {
                    outcome::via(activation_path(m));
                    return Ok(format!("activated element {idx} via AX ({m})"));
                }
            }
            None => {
                if let (Some(px), Some(py)) = (args.x, args.y) {
                    let (sx, sy) = map_xy(scope, px, py)?;
                    if let Some(el) = hit_element(scope, sx, sy) {
                        // ① 自身/近祖先的 AXPress:网页里坐标命中的常是叶子文本节点
                        // (链接内的 AXStaticText),真正可按的 AXLink/AXButton 在父链上。
                        if let Some(press) = unsafe { pressable_self_or_ancestor(&el) } {
                            let (cx, cy) = unsafe { center_of(press.0) }.unwrap_or((sx, sy));
                            let what = unsafe { describe_el(press.0) };
                            let act = ax_attr("AXPress");
                            if unsafe {
                                AXUIElementPerformAction(press.0, act.as_concrete_TypeRef())
                            } == 0
                            {
                                outcome::via("ax_press");
                                return Ok(format!(
                                    "activated element at ({cx:.0}, {cy:.0}) via AX (AXPress){what}"
                                ));
                            }
                        }
                        let role = unsafe { copy_str_attr(el.0, "AXRole") }.unwrap_or_default();
                        if !is_container_role(&role) {
                            if let Some(m) = unsafe { ax_activate(el.0) } {
                                let (cx, cy) = unsafe { center_of(el.0) }.unwrap_or((sx, sy));
                                let what = unsafe { describe_el(el.0) };
                                outcome::via(activation_path(m));
                                return Ok(format!(
                                    "activated element at ({cx:.0}, {cy:.0}) via AX ({m}){what}"
                                ));
                            }
                        }
                    }
                }
            }
        }
    }

    if ax_first && button == "left" && count >= 2 {
        if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize()) {
            let opened = with_entry(scope, idx, |e| {
                if !e.ax.0.is_null()
                    && unsafe { action_names(e.ax.0) }
                        .iter()
                        .any(|a| a == "AXOpen")
                {
                    let act = ax_attr("AXOpen");
                    unsafe { AXUIElementPerformAction(e.ax.0, act.as_concrete_TypeRef()) == 0 }
                } else {
                    false
                }
            })?;
            if opened {
                outcome::via("ax_open");
                return Ok(format!("opened element {idx} via AX (AXOpen)"));
            }
        } else if let (Some(px), Some(py)) = (args.x, args.y) {
            let (sx, sy) = map_xy(scope, px, py)?;
            if let Some(el) = hit_element(scope, sx, sy) {
                if unsafe { action_names(el.0) }.iter().any(|a| a == "AXOpen") {
                    let act = ax_attr("AXOpen");
                    if unsafe { AXUIElementPerformAction(el.0, act.as_concrete_TypeRef()) } == 0 {
                        let what = unsafe { describe_el(el.0) };
                        outcome::via("ax_open");
                        return Ok(format!(
                            "opened element at ({sx:.0}, {sy:.0}) via AX (AXOpen){what}"
                        ));
                    }
                }
            }
        }
    }

    let mut clicked_on = String::new();
    let mut target_window: Option<u32> = bound_window_id(scope);
    let point: Option<(f64, f64)> = match args.element_index.as_ref().and_then(|i| i.to_usize()) {
        Some(idx) => with_entry(scope, idx, |e| {
            if e.ax.0.is_null() {
                return e.center;
            }
            target_window = unsafe { window_id_of(e.ax.0) };
            unsafe { center_of(e.ax.0) }.or(e.center)
        })?,
        None => match (args.x, args.y) {
            (Some(x), Some(y)) => {
                let (sx, sy) = map_xy(scope, x, y)?;
                match hit_element(scope, sx, sy) {
                    Some(el) => {
                        clicked_on = unsafe { describe_el(el.0) };
                        target_window = unsafe { window_id_of(el.0) }.or(target_window);
                        Some(unsafe { snap_or_exact(el.0, sx, sy) })
                    }
                    None => Some((sx, sy)),
                }
            }
            _ => return Err("click needs element_index or x,y".to_string()),
        },
    };

    if let Some((x, y)) = point {
        let pid = pid_or_refuse(pid)?;
        let (down, up, cg_button) = match button {
            "right" => (
                CGEventType::RightMouseDown,
                CGEventType::RightMouseUp,
                CGMouseButton::Right,
            ),
            "middle" => (
                CGEventType::OtherMouseDown,
                CGEventType::OtherMouseUp,
                CGMouseButton::Center,
            ),
            _ => (
                CGEventType::LeftMouseDown,
                CGEventType::LeftMouseUp,
                CGMouseButton::Left,
            ),
        };
        let window = resolve_target_window(pid, target_window, x, y)?;
        // Both halves carry the click state (1,2,3…) and share one event number,
        // or AppKit sees loose halves / N single clicks instead of a double-click.
        use std::time::Duration;
        let send_clicks = || -> Result<bool, String> {
            let acknowledged = unsafe { prepare_input(scope, pid, &window) };
            // 先投一次指针移入(参考实现的协议),悬停态控件才会响应随后的点击。
            let hover = targeted_input::next_event_number();
            let moved = CGEventType::MouseMoved;
            post_mouse(moved, (x, y), CGMouseButton::Left, pid, &window, hover, 0)?;
            std::thread::sleep(Duration::from_millis(10));
            for i in 1..=count as i64 {
                if i > 1 {
                    std::thread::sleep(Duration::from_millis(70));
                }
                let number = targeted_input::next_event_number();
                post_mouse_with(down, (x, y), cg_button, pid, &window, number, i, flags)?;
                std::thread::sleep(Duration::from_millis(hold_ms.unwrap_or(24)));
                post_mouse_with(up, (x, y), cg_button, pid, &window, number, i, flags)?;
            }
            Ok(acknowledged)
        };
        let acknowledged = send_clicks()?;
        outcome::via("window_event");
        return Ok(format!(
            "clicked {button} x{count} at ({x:.0}, {y:.0}){clicked_on}{}",
            focus_note(acknowledged)
        ));
    }

    // AX-first already attempted AXPress for element_index above; nothing left.
    Err("element has no on-screen position to click".to_string())
}

pub(super) fn do_scroll(scope: &ComputerScope, args: &ComputerArgs) -> Result<String, String> {
    let dir = args.direction.as_deref().unwrap_or("down");
    let ax_action = match dir {
        "up" => "AXScrollUpByPage",
        "down" => "AXScrollDownByPage",
        "left" => "AXScrollLeftByPage",
        "right" => "AXScrollRightByPage",
        other => return Err(format!("unknown scroll direction `{other}`")),
    };
    let pages = args.pages.unwrap_or(1.0);

    // Prefer the element's AX scroll action (silent, background) when present.
    if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize()) {
        let n = pages.ceil().max(1.0) as i32;
        // 滚动动作挂在滚动区上;模型给的常是区内的内容元素,沿祖先链找到真正能滚的那个。
        let done = with_entry(scope, idx, |e| {
            if e.ax.0.is_null() {
                return false;
            }
            let Some(target) = (unsafe { self_or_ancestor_with_action(e.ax.0, ax_action, 6) })
            else {
                return false;
            };
            let cf = ax_attr(ax_action);
            // 列出动作却执行失败的控件不少见;有一次成功才算数,否则落到滚轮事件。
            (0..n).fold(false, |ok, _| {
                (unsafe { AXUIElementPerformAction(target.0, cf.as_concrete_TypeRef()) } == 0) || ok
            })
        })?;
        if done {
            outcome::via("ax_scroll");
            return Ok(format!("scrolled {dir} {n} page(s) (AX) on element {idx}"));
        }
    }

    // Fallback: a scroll-wheel event posted to the target pid, stamped with the window
    // under the scroll point (not the key window) so rear same-app windows scroll too.
    let pid = require_pid(scope)?;
    let (point, hinted) = if let Some(idx) = args.element_index.as_ref().and_then(|i| i.to_usize())
    {
        let hinted = with_entry(scope, idx, |e| {
            (!e.ax.0.is_null())
                .then(|| unsafe { window_id_of(e.ax.0) })
                .flatten()
        })
        .ok()
        .flatten();
        // 长文档的内容元素中心常在可视区外;滚轮落在所属滚动区的中心才有效。
        let area = with_entry(scope, idx, |e| {
            (!e.ax.0.is_null())
                .then(|| unsafe { scroll_area_center(e.ax.0) })
                .flatten()
        })
        .ok()
        .flatten();
        (area.or(entry_center(scope, idx).ok()), hinted)
    } else if let (Some(x), Some(y)) = (args.x, args.y) {
        let (sx, sy) = map_xy(scope, x, y)?;
        (Some((sx, sy)), window_id_at(scope, sx, sy))
    } else {
        (None, None)
    };
    // 没有落点就滚本 turn 绑定窗口的中心。
    let (window, (x, y)) = match point {
        Some((x, y)) => (resolve_target_window(pid, hinted, x, y)?, (x, y)),
        None => {
            let window = bound_window_id(scope)
                .and_then(|id| window_by_id(pid, id))
                .ok_or("scroll needs element_index or x,y — no bound window to scroll")?;
            (window, window.center())
        }
    };
    let hover = targeted_input::next_event_number();
    let moved = CGEventType::MouseMoved;
    post_mouse(moved, (x, y), CGMouseButton::Left, pid, &window, hover, 0)?;
    let amount = (pages * 120.0).round() as i32;
    let (dy, dx) = match dir {
        "up" => (amount, 0),
        "down" => (-amount, 0),
        "left" => (0, amount),
        _ => (0, -amount),
    };
    let src = source()?;
    let ev = CGEvent::new_scroll_event(src, ScrollEventUnit::LINE, 2, dy, dx, 0)
        .map_err(|_| "failed to create scroll event".to_string())?;
    targeted_input::stamp_window(&ev, &window, x, y)?;
    targeted_input::post(&ev, pid);
    outcome::via("window_event");
    Ok(format!("scrolled {dir} {pages} page(s)"))
}

pub(super) fn do_drag(scope: &ComputerScope, args: &ComputerArgs) -> Result<String, String> {
    // 端点:元素号取该元素此刻的中心,否则取截图像素坐标;两端可以混用。
    let endpoint = |idx: &Option<super::super::FlexIndex>, x: Option<f64>, y: Option<f64>| {
        match (
        idx.as_ref().and_then(|i| i.to_usize()),
        x,
        y,
    ) {
        (Some(i), _, _) => with_entry(scope, i, |e| {
            if e.ax.0.is_null() {
                e.center
            } else {
                unsafe { center_of(e.ax.0) }.or(e.center)
            }
        })?
        .ok_or_else(|| format!("element {i} has no on-screen position")),
        (None, Some(x), Some(y)) => map_xy(scope, x, y),
        _ => Err(
            "drag needs a start (from_element_index or from_x,from_y) and an end (to_element_index or to_x,to_y)"
                .to_string(),
        ),
    }
    };
    let (fx, fy) = endpoint(&args.from_element_index, args.from_x, args.from_y)?;
    let (tx, ty) = endpoint(&args.to_element_index, args.to_x, args.to_y)?;
    let (flags, hold_ms) = pointer_extras(args)?;
    // Drag is fully synthetic — requires a real pid (process-only delivery,
    // never the global stream that would seize the user's cursor).
    let pid = require_pid(scope)?;
    // Route the whole drag to the window under the START point (not the app key
    // window) so a drag begun in a rear same-app window stays in that window.
    let hinted = match args
        .from_element_index
        .as_ref()
        .and_then(|index| index.to_usize())
    {
        Some(index) => with_entry(scope, index, |entry| unsafe { window_id_of(entry.ax.0) })?
            .or_else(|| bound_window_id(scope)),
        None => window_id_at(scope, fx, fy),
    };
    let window = resolve_target_window(pid, hinted, fx, fy)?;
    let acknowledged = unsafe { prepare_input(scope, pid, &window) };
    let left = CGMouseButton::Left;
    let (moved, down, dragged, up) = (
        CGEventType::MouseMoved,
        CGEventType::LeftMouseDown,
        CGEventType::LeftMouseDragged,
        CGEventType::LeftMouseUp,
    );
    let hover = targeted_input::next_event_number();
    post_mouse(moved, (fx, fy), left, pid, &window, hover, 0)?;
    // 按下、拖动、抬起共用一个事件号,AppKit 才认作同一次拖拽。
    let n = targeted_input::next_event_number();
    post_mouse_with(down, (fx, fy), left, pid, &window, n, 1, flags)?;
    // 长按后再拖:列表重排、图标抓取这类交互要先按住一会儿才进入拖拽态。
    if let Some(ms) = hold_ms {
        std::thread::sleep(std::time::Duration::from_millis(ms));
    }
    let steps = 12;
    for i in 1..=steps {
        let t = i as f64 / steps as f64;
        std::thread::sleep(std::time::Duration::from_millis(8));
        let at = (fx + (tx - fx) * t, fy + (ty - fy) * t);
        post_mouse_with(dragged, at, left, pid, &window, n, 0, flags)?;
    }
    post_mouse_with(up, (tx, ty), left, pid, &window, n, 1, flags)?;
    outcome::via("window_event");
    Ok(format!(
        "dragged ({fx:.0},{fy:.0}) → ({tx:.0},{ty:.0}){}",
        focus_note(acknowledged)
    ))
}
