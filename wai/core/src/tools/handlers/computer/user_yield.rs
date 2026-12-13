//! 物理输入让位:用户一旦在 wai 操作期间亲手介入,wai 立刻停手、把控制权交还。
//!
//! 借鉴 Codex Computer Use 的 `UserInterruptedIntervention`,但 wai 的实现更轻、零额外
//! 权限(全部走 `CGEventSourceSecondsSinceLastEventType(HIDSystemState, …)`,不需要
//! Input Monitoring 的事件 tap)。
//!
//! **信号 = 真实的硬件「交互」事件**:鼠标按下(左/右/中)、滚轮、键盘按键(含裸修饰键)。
//! 判定:HID 计数器「距上一次该类事件的秒数」< 距 arm 的流逝时间 ⟺ arm 之后发生过
//! 真人输入。一旦发生,计数器与流逝时间同步增长,不等式在本 turn 内持续成立——即
//! 「暂停,直到 wai 重新 get_app_state(重新 arm)才能继续」。
//!
//! **v2(2026-06-12)·吸取 Music 会话三连误停的教训**:v1 以「真实光标位移 >8pt」为
//! 鼠标信号——前提(wai 从不移动真实光标,位移必为真人)虽对,但「动了鼠标」≠「在操作
//! 目标 app」:岛是非激活面板,用户点过一次目标 app 后系统焦点便一直挂在它身上,此后
//! 用户哪怕只是挪动光标看屏幕、去点岛上的发送,也会触发让位,一个 Music 会话误停三次。
//! v2 改为只认**点击/滚轮/按键**这类真交互(光标悬停/路过不算),并由调用方
//! (computer.rs 预检)再加一道**空间闸**:鼠标信号还要求光标此刻悬在目标窗口区域内。
//!
//! wai 合成的输入(CombinedSessionState 源 + `post_to_pid`)完全绕过 window server 的
//! 事件流,经实验证实(2026-06-11,本机)连 combined 计数器都不更新,更不会污染 HID
//! 计数器——所以这些计数器读到的必然是真人。若未来 macOS 改变此行为(表现:wai 每次
//! 合成动作后下一个动作必假停),可用环境变量一键关闭对应信号路:
//! `WAI_COMPUTER_KEYBOARD_YIELD=0` / `WAI_COMPUTER_MOUSE_YIELD=0`。
//!
//! 注意:本模块只回答「用户是否亲手发生过交互」。**争用域**(焦点是否目标 app、光标
//! 是否在目标窗口内)由调用方结合 AXFocusedApplication 与快照窗口几何判定。

use core_graphics::event::CGEvent;
use core_graphics::event_source::CGEventSource;
use core_graphics::event_source::CGEventSourceStateID;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::Instant;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    /// 距「指定事件源状态」上一次某类事件的秒数。HIDSystemState 只统计真实硬件事件。
    fn CGEventSourceSecondsSinceLastEventType(state: i32, event_type: u32) -> f64;
}

/// kCGEventSourceStateHIDSystemState
const HID_STATE: i32 = 1;
/// 鼠标交互事件类型(kCGEventLeftMouseDown / RightMouseDown / OtherMouseDown / ScrollWheel)。
/// 刻意不含 MouseMoved——悬停/路过不是交互(v1 的误停根源)。
const MOUSE_EVENTS: [u32; 4] = [1, 3, 25, 22];
/// 键盘交互事件类型(kCGEventKeyDown / FlagsChanged 裸修饰键,如单按 ⌘;wai 从不合成它)。
const KEYBOARD_EVENTS: [u32; 2] = [10, 12];

/// 本 turn 的 arm 时刻基线。换 turn 自动重置。
struct Baseline {
    turn: String,
    armed: Instant,
    /// 粘性暂停:一旦调用方(dispatch)确认「信号 + 争用域」双成立,整 turn 锁定让位——
    /// 后续动作直接拒绝,`arm()` 也不会清除;只有**新 turn**(用户重新下达指令)才复位。
    /// 这是「我一动手它就该停」的落点:没有它,暂停只对单个动作生效,模型重试就又动了。
    tripped: Option<&'static str>,
}

fn baseline() -> &'static Mutex<Option<Baseline>> {
    static B: OnceLock<Mutex<Option<Baseline>>> = OnceLock::new();
    B.get_or_init(|| Mutex::new(None))
}

/// 让位暂停文案的稳定前缀;handle 层据此识别「用户接管」并终止来源 exec cell。
pub(crate) const PAUSE_PREFIX: &str = "已暂停:检测到你正在亲手操作";

/// 当前真实硬件光标位置(屏幕点,左上原点)。NULL 事件的 location 即当前指针位置。
/// 供调用方做「光标是否在目标窗口内」的空间闸。
pub(crate) fn cursor_pos() -> Option<(f64, f64)> {
    let src = CGEventSource::new(CGEventSourceStateID::CombinedSessionState).ok()?;
    let ev = CGEvent::new(src).ok()?;
    let p = ev.location();
    Some((p.x, p.y))
}

/// wai 自家窗口中高于此层的视作穿透叠层(虚拟光标);岛在 statusBar 层,低于此值。
pub(crate) const PASSTHROUGH_LAYER_MIN: i32 = 500;

/// 光标命中测试是否跳过该窗口:自家只跳穿透叠层(点岛不算操作目标);别家非 0 层窗口
/// 只在铺满整屏时跳过(程序坞这类透明容器压在所有窗口之上,不代表用户在点它)。
pub(crate) fn skip_for_pointer_hit(own_window: bool, layer: i32, covers_display: bool) -> bool {
    if own_window {
        return layer >= PASSTHROUGH_LAYER_MIN;
    }
    layer != 0 && covers_display
}

/// 窗口矩形是否盖满整块屏幕(容 1pt 误差);矩形均为 (x, y, w, h)。
pub(crate) fn covers_display(window: (f64, f64, f64, f64), display: (f64, f64, f64, f64)) -> bool {
    const SLACK: f64 = 1.0;
    window.0 <= display.0 + SLACK
        && window.1 <= display.1 + SLACK
        && window.0 + window.2 >= display.0 + display.2 - SLACK
        && window.1 + window.3 >= display.1 + display.3 - SLACK
}

/// 键盘信号开关(默认开)。
fn keyboard_enabled() -> bool {
    !matches!(
        std::env::var("WAI_COMPUTER_KEYBOARD_YIELD").as_deref(),
        Ok("0") | Ok("false")
    )
}

/// 鼠标信号开关(默认开)。
fn mouse_enabled() -> bool {
    !matches!(
        std::env::var("WAI_COMPUTER_MOUSE_YIELD").as_deref(),
        Ok("0") | Ok("false")
    )
}

/// arm 之后是否发生过给定类型的真人硬件事件。0.05s 余量滤计时噪声。
fn hw_since_arm(event_types: &[u32], elapsed_secs: f64) -> bool {
    event_types.iter().any(|et| {
        let since = unsafe { CGEventSourceSecondsSinceLastEventType(HID_STATE, *et) };
        since + 0.05 < elapsed_secs
    })
}

/// 在一个 turn 的交互开始时(`get_app_state`)确保基线存在 —— 仅 arm,绝不触发让位。
///
/// **同一 turn 内不刷新**(2026-07-05 实录修复):模型的循环是「动作 → get_app_state →
/// 动作 → …」,旧版每次 get_app_state 都重置基线,等于把两次动作**之间**发生的真人输入
/// 信号全部洗掉——用户挪窗口、敲键盘,wai 照样继续操作,接管形同虚设。现在基线一个 turn
/// 只建一次,检测窗口覆盖整个 turn(HID 计数器不等式在 turn 内持续成立,见模块头)。
pub(crate) fn arm(turn_id: &str) {
    let mut g = baseline().lock().unwrap();
    match g.as_ref() {
        Some(b) if b.turn == turn_id => {} // 同 turn:保持原基线与粘性状态
        _ => {
            *g = Some(Baseline {
                turn: turn_id.to_string(),
                armed: Instant::now(),
                tripped: None,
            });
        }
    }
}

/// 本 turn 是否已被粘性锁定让位(dispatch 双确认后 latch)。锁定后所有动作应直接拒绝,
/// 不再重查争用域——用户已经明确接管过一次,本轮不该再动。
pub(crate) fn paused(turn_id: &str) -> Option<&'static str> {
    let g = baseline().lock().unwrap();
    match g.as_ref() {
        Some(b) if b.turn == turn_id => b.tripped,
        _ => None,
    }
}

/// 调用方在「物理信号 + 争用域」双确认后锁定本 turn 的让位。幂等。
pub(crate) fn latch_pause(turn_id: &str, kind: &'static str) {
    let mut g = baseline().lock().unwrap();
    match g.as_mut() {
        Some(b) if b.turn == turn_id => b.tripped = Some(kind),
        _ => {
            *g = Some(Baseline {
                turn: turn_id.to_string(),
                armed: Instant::now(),
                tripped: Some(kind),
            });
        }
    }
}

/// 在执行一个「会改变状态」的动作前调用:若用户在本 turn 内发生过真实交互(点击/滚轮/
/// 按键),返回信号种类(`"鼠标"` / `"键盘"`,用于提示语);否则 `None`。首次见到某 turn
/// 时自动 arm 并放行。只报「原始信号」;粘性锁定用 `paused()`/`latch_pause()`。
pub(crate) fn intervened(turn_id: &str) -> Option<&'static str> {
    let mut g = baseline().lock().unwrap();
    match g.as_ref() {
        Some(b) if b.turn == turn_id => {
            let elapsed = b.armed.elapsed().as_secs_f64();
            if mouse_enabled() && hw_since_arm(&MOUSE_EVENTS, elapsed) {
                Some("鼠标")
            } else if keyboard_enabled() && hw_since_arm(&KEYBOARD_EVENTS, elapsed) {
                Some("键盘")
            } else {
                None
            }
        }
        // 没有基线,或基线属于上一个 turn:为当前 turn 重新 arm,本次放行。
        _ => {
            *g = Some(Baseline {
                turn: turn_id.to_string(),
                armed: Instant::now(),
                tripped: None,
            });
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 基线状态机(HID 计数器无法在单测里制造,只验证 arm/latch/paused 的粘性机器)。
    /// 基线是全局单槽,断言必须串行 —— 合并为一个测试,避免并行测试互踩。
    #[test]
    fn baseline_state_machine() {
        // ① 同 turn 重复 arm 不得刷新基线时刻(否则「动作→读状态→动作」循环把
        //    两次动作之间的真人输入信号洗掉——2026-07-05 实录接管失效的根因)。
        arm("turn-window");
        let first = baseline().lock().unwrap().as_ref().unwrap().armed;
        std::thread::sleep(std::time::Duration::from_millis(15));
        arm("turn-window");
        let second = baseline().lock().unwrap().as_ref().unwrap().armed;
        assert_eq!(first, second, "arm() must not refresh the baseline within a turn");

        // ② latch 后同 turn 的 arm 不清除;新 turn 复位。
        arm("turn-a");
        assert_eq!(paused("turn-a"), None);
        latch_pause("turn-a", "鼠标");
        assert_eq!(paused("turn-a"), Some("鼠标"));
        arm("turn-a"); // 模型继续 get_app_state:锁定保持
        assert_eq!(paused("turn-a"), Some("鼠标"));
        arm("turn-b"); // 用户重新下达指令(新 turn):复位
        assert_eq!(paused("turn-b"), None);
        assert_eq!(paused("turn-a"), None);
    }

    #[test]
    fn pointer_hit_skips_fullscreen_chrome_but_keeps_island_and_panels() {
        let screen = (0.0, 0.0, 1800.0, 1169.0);
        // 程序坞的全屏透明窗口(layer 20)压在所有普通窗口之上,必须跳过。
        assert!(skip_for_pointer_hit(
            false,
            20,
            covers_display(screen, screen)
        ));
        // 桌面/墙纸这类负层全屏容器同样跳过。
        assert!(skip_for_pointer_hit(
            false,
            -2147483603,
            covers_display(screen, screen)
        ));
        // 菜单栏、别家悬浮面板不铺满屏幕,保留:点它们不算操作目标。
        assert!(!skip_for_pointer_hit(
            false,
            24,
            covers_display((0.0, 0.0, 1800.0, 39.0), screen)
        ));
        assert!(!skip_for_pointer_hit(
            false,
            27,
            covers_display((560.0, 0.0, 680.0, 580.0), screen)
        ));
        // 普通窗口永远参与命中。
        assert!(!skip_for_pointer_hit(
            false,
            0,
            covers_display(screen, screen)
        ));
        // 自家:岛保留,虚拟光标叠层跳过。
        assert!(!skip_for_pointer_hit(true, 25, false));
        assert!(skip_for_pointer_hit(true, 1000, true));
    }

    #[test]
    fn covers_display_tolerates_rounding_only() {
        let screen = (0.0, 0.0, 1800.0, 1169.0);
        assert!(covers_display((0.5, 0.0, 1799.5, 1169.0), screen));
        assert!(!covers_display((0.0, 39.0, 1800.0, 1130.0), screen));
        let second = (1800.0, 0.0, 1440.0, 900.0);
        assert!(covers_display(second, second));
        assert!(!covers_display(screen, second));
    }
}
