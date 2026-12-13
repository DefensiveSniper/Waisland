//! 窗口定向的合成鼠标输入:事件写上窗口号与窗口内坐标,后台目标先收合成激活通知再收点击。
//! 只投递到目标进程,真实光标与用户的前台 app 都不变。

use std::os::raw::c_void;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::sync::atomic::AtomicI64;
use std::sync::atomic::Ordering;

use core_graphics::event::CGEvent;
use core_graphics::event::CGEventType;
use core_graphics::event::CGMouseButton;
use core_graphics::event::EventField;
use core_graphics::event_source::CGEventSource;
use core_graphics::event_source::CGEventSourceStateID;
use core_graphics::geometry::CGPoint;
use foreign_types::ForeignType;
use objc2::encode::Encode;
use objc2::encode::Encoding;
use objc2::msg_send;
use objc2::rc::autoreleasepool;
use objc2::runtime::AnyObject;

use super::appkit;

/// NSEvent 窗口号在 CGEvent 里的字段,AppKit 按它路由;为 0 的鼠标事件会被丢弃。
const FIELD_WINDOW_NUMBER: u32 = 51;
const FIELD_MOUSE_SUBTYPE: u32 = 7;
const MOUSE_SUBTYPE_TOUCH: i64 = 3;

const NS_APPKIT_DEFINED: usize = 13;
const NS_PROCESS_NOTIFICATION: usize = 21;
const SUBTYPE_APP_ACTIVATED: i16 = 1;
const SUBTYPE_APP_DEACTIVATED: i16 = 2;
const SUBTYPE_LOST_KEY_FOCUS: i16 = 0x1000;
/// 窗口级激活通知携带的标志位,不是键盘修饰键。
const WINDOW_ACTIVATION_FLAGS: usize = 0xC0000;
const CLOCK_UPTIME_RAW: u32 = 8;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventSetTimestamp(event: *mut c_void, timestamp: u64);
    fn CGEventSetLocation(event: *mut c_void, location: CGPoint);
}

unsafe extern "C" {
    fn clock_gettime_nsec_np(clock_id: u32) -> u64;
}

/// 事件投向的窗口:CGWindowID + 全局屏幕边框 (x, y, w, h),左上原点。
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct TargetWindow {
    pub(crate) id: u32,
    pub(crate) bounds: (f64, f64, f64, f64),
}

impl TargetWindow {
    pub(crate) fn contains(&self, x: f64, y: f64) -> bool {
        let (wx, wy, ww, wh) = self.bounds;
        x >= wx && x <= wx + ww && y >= wy && y <= wy + wh
    }

    pub(crate) fn center(&self) -> (f64, f64) {
        let (wx, wy, ww, wh) = self.bounds;
        (wx + ww / 2.0, wy + wh / 2.0)
    }

    /// 全局点 → 窗口内坐标(左上原点,不翻转)。
    pub(crate) fn local(&self, x: f64, y: f64) -> (f64, f64) {
        (x - self.bounds.0, y - self.bounds.1)
    }
}

type SetWindowLocation = unsafe extern "C" fn(*mut c_void, CGPoint);

/// 私有 SPI `CGEventSetWindowLocation`(SkyLight 经 CoreGraphics 再导出),运行时按名解析。
fn set_window_location() -> Option<SetWindowLocation> {
    static SYMBOL: OnceLock<usize> = OnceLock::new();
    let addr = *SYMBOL.get_or_init(|| {
        let symbol =
            unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"CGEventSetWindowLocation".as_ptr()) };
        symbol as usize
    });
    (addr != 0).then(|| unsafe { std::mem::transmute::<usize, SetWindowLocation>(addr) })
}

/// 按下与抬起共用一个事件号,AppKit 才认作同一次点击;每次点击取新号。
pub(crate) fn next_event_number() -> i64 {
    static NEXT: AtomicI64 = AtomicI64::new(1000);
    NEXT.fetch_add(1, Ordering::Relaxed)
}

/// 给鼠标或滚轮事件写上落点与窗口身份。缺窗口内坐标的事件同样会被丢弃,所以 SPI 不可用直接报错。
pub(crate) fn stamp_window(
    ev: &CGEvent,
    window: &TargetWindow,
    x: f64,
    y: f64,
) -> Result<(), String> {
    let set_location = set_window_location().ok_or(
        "window-targeted input is unavailable on this macOS version (CGEventSetWindowLocation is missing)",
    )?;
    let id = i64::from(window.id);
    ev.set_integer_value_field(FIELD_WINDOW_NUMBER, id);
    ev.set_integer_value_field(EventField::MOUSE_EVENT_WINDOW_UNDER_MOUSE_POINTER, id);
    ev.set_integer_value_field(
        EventField::MOUSE_EVENT_WINDOW_UNDER_MOUSE_POINTER_THAT_CAN_HANDLE_THIS_EVENT,
        id,
    );
    let (lx, ly) = window.local(x, y);
    unsafe {
        CGEventSetLocation(ev.as_ptr() as *mut c_void, CGPoint::new(x, y));
        set_location(ev.as_ptr() as *mut c_void, CGPoint::new(lx, ly));
    }
    Ok(())
}

/// 窗口定向的鼠标事件。`click_state`:移动与拖动传 0,按下/抬起传第几击。
pub(crate) fn mouse_event(
    ty: CGEventType,
    x: f64,
    y: f64,
    button: CGMouseButton,
    window: &TargetWindow,
    number: i64,
    click_state: i64,
) -> Result<CGEvent, String> {
    let source = CGEventSource::new(CGEventSourceStateID::CombinedSessionState)
        .map_err(|_| "failed to create CGEventSource".to_string())?;
    let ev = CGEvent::new_mouse_event(source, ty, CGPoint::new(x, y), button)
        .map_err(|_| "failed to create mouse event".to_string())?;
    ev.set_integer_value_field(EventField::MOUSE_EVENT_NUMBER, number);
    ev.set_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE, click_state);
    ev.set_integer_value_field(FIELD_MOUSE_SUBTYPE, MOUSE_SUBTYPE_TOUCH);
    stamp_window(&ev, window, x, y)?;
    Ok(ev)
}

/// 盖上发送时刻的时间戳后投递给目标进程。
pub(crate) fn post(ev: &CGEvent, pid: i32) {
    unsafe {
        CGEventSetTimestamp(
            ev.as_ptr() as *mut c_void,
            clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
        )
    };
    ev.post_to_pid(pid);
}

// MARK: - 合成焦点

#[repr(C)]
#[derive(Default)]
struct ProcessSerialNumber {
    high: u32,
    low: u32,
}

/// 窗口服务器眼中的真实前台进程。合成激活改不了它;前台是 Electron app 时 AX 读不到,这里读得到。
pub(crate) fn real_front_pid() -> Option<i32> {
    type GetFrontProcess = unsafe extern "C" fn(*mut ProcessSerialNumber) -> i16;
    type GetProcessPid = unsafe extern "C" fn(*const ProcessSerialNumber, *mut i32) -> i32;
    static SYMBOLS: OnceLock<(usize, usize)> = OnceLock::new();
    let (front, pid_of) = *SYMBOLS.get_or_init(|| {
        let front = unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"GetFrontProcess".as_ptr()) };
        let pid_of = unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"GetProcessPID".as_ptr()) };
        (front as usize, pid_of as usize)
    });
    if front == 0 || pid_of == 0 {
        return None;
    }
    let get_front = unsafe { std::mem::transmute::<usize, GetFrontProcess>(front) };
    let get_pid = unsafe { std::mem::transmute::<usize, GetProcessPid>(pid_of) };
    let mut psn = ProcessSerialNumber::default();
    let mut pid = 0;
    let ok = unsafe { get_front(&mut psn) } == 0 && unsafe { get_pid(&psn, &mut pid) } == 0;
    (ok && pid > 0).then_some(pid)
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Held {
    pid: i32,
    turn: String,
}

#[derive(Default)]
struct FocusState {
    held: Option<Held>,
    watched_turn: Option<String>,
}

fn focus_state() -> &'static Mutex<FocusState> {
    static STATE: OnceLock<Mutex<FocusState>> = OnceLock::new();
    STATE.get_or_init(|| Mutex::new(FocusState::default()))
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct FocusPlan {
    pub(crate) activate: bool,
    pub(crate) release: Option<i32>,
}

/// 目标已是真实前台,或已持有合成焦点且仍自认在前台 → 不再激活。另一个持有者若不是真实
/// 前台就先撤掉:同一时刻只让一个 app 以为自己在前台;真实前台的 app 永远不发失活。
pub(crate) fn plan_focus(
    held: Option<i32>,
    pid: i32,
    real_front: Option<i32>,
    target_believes_front: bool,
) -> FocusPlan {
    FocusPlan {
        activate: real_front != Some(pid) && !(held == Some(pid) && target_believes_front),
        release: held.filter(|h| *h != pid && real_front != Some(*h)),
    }
}

pub(crate) fn held_pid() -> Option<i32> {
    focus_state().lock().unwrap().held.as_ref().map(|h| h.pid)
}

pub(crate) fn hold(pid: i32, turn: &str) {
    focus_state().lock().unwrap().held = Some(Held {
        pid,
        turn: turn.to_string(),
    });
}

/// 清掉该 pid 的持有记录,返回它此前是否被持有。
pub(crate) fn forget(pid: i32) -> bool {
    let mut state = focus_state().lock().unwrap();
    if state.held.as_ref().is_some_and(|h| h.pid == pid) {
        state.held = None;
        return true;
    }
    false
}

/// 该 turn 持有的合成焦点(不清除,撤销由调用方经 `forget` 完成)。
pub(crate) fn held_for_turn(turn: &str) -> Option<i32> {
    let state = focus_state().lock().unwrap();
    state
        .held
        .as_ref()
        .filter(|h| h.turn == turn)
        .map(|h| h.pid)
}

/// 本 turn 持有合成焦点且还没挂过收尾监听时返回 true(每个 turn 只返回一次)。
pub(crate) fn claim_turn_watch(turn: &str) -> bool {
    let mut state = focus_state().lock().unwrap();
    let holds = state.held.as_ref().is_some_and(|h| h.turn == turn);
    if !holds || state.watched_turn.as_deref() == Some(turn) {
        return false;
    }
    state.watched_turn = Some(turn.to_string());
    true
}

#[repr(C)]
#[derive(Clone, Copy)]
struct EncPoint {
    x: f64,
    y: f64,
}

unsafe impl Encode for EncPoint {
    const ENCODING: Encoding = Encoding::Struct("CGPoint", &[Encoding::Double, Encoding::Double]);
}

#[repr(transparent)]
#[derive(Clone, Copy)]
struct EventRef(*mut c_void);

unsafe impl Encode for EventRef {
    const ENCODING: Encoding = Encoding::Pointer(&Encoding::Struct("__CGEvent", &[]));
}

/// 经 NSEvent 构造的进程通知事件(激活/失活/失去键盘焦点),桥接成 CGEvent。
fn notification_event(
    ty: usize,
    subtype: i16,
    window: u32,
    flags: usize,
) -> Result<CGEvent, String> {
    let cls = appkit::class(c"NSEvent")?;
    autoreleasepool(|_| {
        let context: *mut AnyObject = std::ptr::null_mut();
        let origin = EncPoint { x: 0.0, y: 0.0 };
        let ns: *mut AnyObject = unsafe {
            msg_send![
                cls,
                otherEventWithType: ty,
                location: origin,
                modifierFlags: flags,
                timestamp: 0.0_f64,
                windowNumber: window as isize,
                context: context,
                subtype: subtype,
                data1: 0_isize,
                data2: 0_isize
            ]
        };
        if ns.is_null() {
            return Err("could not create a focus notification event".to_string());
        }
        let bridged: EventRef = unsafe { msg_send![ns, CGEvent] };
        if bridged.0.is_null() {
            return Err("could not bridge the focus notification event".to_string());
        }
        unsafe { core_foundation_sys::base::CFRetain(bridged.0 as _) };
        Ok(unsafe { CGEvent::from_ptr(bridged.0 as _) })
    })
}

/// 激活目标。窗口自报了激活点就发窗口级通知并在该点补一次按下/抬起(参考实现的协议),
/// 否则发 app 级通知。激活点只用 AXActivationPoint,不猜中心,免得点到控件。
pub(crate) fn post_activation(
    pid: i32,
    activation: Option<(&TargetWindow, (f64, f64))>,
) -> Result<(), String> {
    let Some((window, (ax, ay))) = activation else {
        post(
            &notification_event(NS_APPKIT_DEFINED, SUBTYPE_APP_ACTIVATED, 0, 0)?,
            pid,
        );
        return Ok(());
    };
    let notice = notification_event(
        NS_APPKIT_DEFINED,
        SUBTYPE_APP_ACTIVATED,
        window.id,
        WINDOW_ACTIVATION_FLAGS,
    )?;
    let down = mouse_event(
        CGEventType::LeftMouseDown,
        ax,
        ay,
        CGMouseButton::Left,
        window,
        1,
        1,
    )?;
    let up = mouse_event(
        CGEventType::LeftMouseUp,
        ax,
        ay,
        CGMouseButton::Left,
        window,
        2,
        1,
    )?;
    for ev in [&notice, &down, &up] {
        post(ev, pid);
    }
    Ok(())
}

/// 撤掉合成焦点:先失去键盘焦点,再失活。
pub(crate) fn post_deactivation(pid: i32) -> Result<(), String> {
    let lost = notification_event(NS_PROCESS_NOTIFICATION, SUBTYPE_LOST_KEY_FOCUS, 0, 0)?;
    let deactivated = notification_event(NS_APPKIT_DEFINED, SUBTYPE_APP_DEACTIVATED, 0, 0)?;
    post(&lost, pid);
    post(&deactivated, pid);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const WINDOW: TargetWindow = TargetWindow {
        id: 4242,
        bounds: (100.0, 50.0, 400.0, 300.0),
    };

    #[test]
    fn window_local_point_is_offset_from_the_top_left_without_flipping() {
        assert_eq!(WINDOW.local(130.0, 70.0), (30.0, 20.0));
        assert!(WINDOW.contains(500.0, 350.0));
        assert!(!WINDOW.contains(99.0, 60.0));
        assert_eq!(WINDOW.center(), (300.0, 200.0));
    }

    #[test]
    fn mouse_event_carries_window_identity_number_and_click_state() {
        let ev = mouse_event(
            CGEventType::LeftMouseDown,
            130.0,
            70.0,
            CGMouseButton::Left,
            &WINDOW,
            77,
            2,
        )
        .expect("event");
        assert_eq!(ev.get_integer_value_field(FIELD_WINDOW_NUMBER), 4242);
        assert_eq!(
            ev.get_integer_value_field(EventField::MOUSE_EVENT_WINDOW_UNDER_MOUSE_POINTER),
            4242
        );
        assert_eq!(
            ev.get_integer_value_field(EventField::MOUSE_EVENT_NUMBER),
            77
        );
        assert_eq!(
            ev.get_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE),
            2
        );
        assert_eq!(
            ev.get_integer_value_field(FIELD_MOUSE_SUBTYPE),
            MOUSE_SUBTYPE_TOUCH
        );
    }

    #[test]
    fn focus_notifications_bridge_to_cg_events() {
        for (ty, subtype, window, flags) in [
            (
                NS_APPKIT_DEFINED,
                SUBTYPE_APP_ACTIVATED,
                4242,
                WINDOW_ACTIVATION_FLAGS,
            ),
            (NS_APPKIT_DEFINED, SUBTYPE_APP_DEACTIVATED, 0, 0),
            (NS_PROCESS_NOTIFICATION, SUBTYPE_LOST_KEY_FOCUS, 0, 0),
        ] {
            let ev = notification_event(ty, subtype, window, flags).expect("notification");
            assert_eq!(
                ev.get_integer_value_field(FIELD_WINDOW_NUMBER),
                i64::from(window)
            );
        }
    }

    #[test]
    fn plan_never_deactivates_the_real_front_app() {
        assert_eq!(
            plan_focus(None, 10, Some(10), false),
            FocusPlan {
                activate: false,
                release: None
            }
        );
        assert_eq!(
            plan_focus(Some(10), 10, Some(3), true),
            FocusPlan {
                activate: false,
                release: None
            }
        );
        assert_eq!(
            plan_focus(Some(10), 10, Some(3), false),
            FocusPlan {
                activate: true,
                release: None
            }
        );
        assert_eq!(
            plan_focus(Some(20), 10, Some(3), false),
            FocusPlan {
                activate: true,
                release: Some(20)
            }
        );
        assert_eq!(
            plan_focus(Some(20), 10, Some(20), false),
            FocusPlan {
                activate: true,
                release: None
            }
        );
    }

    #[test]
    fn turn_watch_is_claimed_once_per_holding_turn() {
        hold(501, "turn-a");
        assert!(claim_turn_watch("turn-a"));
        assert!(!claim_turn_watch("turn-a"));
        assert!(!claim_turn_watch("turn-b"));
        assert_eq!(held_for_turn("turn-a"), Some(501));
        assert_eq!(held_for_turn("turn-b"), None);
        assert!(forget(501));
        assert!(!forget(501));
        assert_eq!(held_pid(), None);
    }
}
