//! 会话保活:computer 工具活跃期间持有 IOPMAssertion(PreventUserIdleDisplaySleep),
//! 防止长任务跑到一半被熄屏→锁屏打断(对齐 Codex Computer Use 的同名机制,其二进制里
//! 就是 `PreventUserIdleDisplaySleep`)。
//!
//! 设计:每次 computer 动作调 `touch()` 顺延一个空闲截止时刻;首次 touch 创建断言并
//! 拉起一条 watchdog 线程,空闲超时(默认 180s,可调 meta `keep_awake_idle_ms`)后释放
//! 断言、线程退出——不常驻、不影响系统正常休眠策略。断言只阻止**显示器**因空闲变暗/
//! 睡眠,不阻止用户合盖或手动锁屏(那是用户明确意图,应让位)。
//!
//! 开关:env `WAI_COMPUTER_KEEP_AWAKE=0` 或 flags `[feature] keep_awake = false`。
//! 全部 best-effort:IOKit 调用失败只记一次日志,绝不影响动作本身。

use std::sync::Mutex;
use std::sync::OnceLock;
use std::time::Duration;
use std::time::Instant;

use core_foundation::base::TCFType;
use core_foundation::string::CFString;
use core_foundation::string::CFStringRef;

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOPMAssertionCreateWithName(
        assertion_type: CFStringRef,
        assertion_level: u32,
        assertion_name: CFStringRef,
        assertion_id: *mut u32,
    ) -> i32;
    fn IOPMAssertionRelease(assertion_id: u32) -> i32;
}

const LEVEL_ON: u32 = 255; // kIOPMAssertionLevelOn
/// 最后一次动作后再保持亮屏多久(可调 meta `keep_awake_idle_ms`)。
const DEFAULT_IDLE_MS: u64 = 180_000;

struct State {
    assertion: Option<u32>,
    deadline: Instant,
    watchdog_alive: bool,
}

fn state() -> &'static Mutex<State> {
    static STATE: OnceLock<Mutex<State>> = OnceLock::new();
    STATE.get_or_init(|| {
        Mutex::new(State {
            assertion: None,
            deadline: Instant::now(),
            watchdog_alive: false,
        })
    })
}

fn enabled() -> bool {
    if matches!(
        std::env::var("WAI_COMPUTER_KEEP_AWAKE").as_deref(),
        Ok("0") | Ok("false")
    ) {
        return false;
    }
    super::flags::feature_enabled("keep_awake", true)
}

/// 记录"computer 工具此刻活跃":确保断言存在并顺延释放时刻。每个动作入口调用,开销
/// 为一次锁 + 偶尔一次 IOKit 调用。
pub(crate) fn touch() {
    if !enabled() {
        return;
    }
    let idle = Duration::from_millis(super::flags::meta_u64("keep_awake_idle_ms", DEFAULT_IDLE_MS));
    let mut st = state().lock().unwrap();
    st.deadline = Instant::now() + idle;
    if st.assertion.is_none() {
        let kind = CFString::new("PreventUserIdleDisplaySleep");
        let name = CFString::new("wai 正在执行屏幕操作");
        let mut id: u32 = 0;
        let err = unsafe {
            IOPMAssertionCreateWithName(
                kind.as_concrete_TypeRef(),
                LEVEL_ON,
                name.as_concrete_TypeRef(),
                &mut id,
            )
        };
        if err == 0 {
            st.assertion = Some(id);
        } else {
            // 只报一次,避免每个动作刷屏。
            static WARNED: OnceLock<()> = OnceLock::new();
            WARNED.get_or_init(|| {
                eprintln!("[computer] keep-awake assertion failed (IOReturn {err}); 长任务期间屏幕可能自动睡眠");
            });
            return;
        }
    }
    if !st.watchdog_alive {
        st.watchdog_alive = true;
        std::thread::Builder::new()
            .name("wai-keep-awake".into())
            .spawn(watchdog)
            .map_err(|_| {
                // spawn 失败(极罕见):直接释放断言,别留一个永远没人回收的断言。
                if let Some(id) = st.assertion.take() {
                    unsafe { IOPMAssertionRelease(id) };
                }
                st.watchdog_alive = false;
            })
            .ok();
    }
}

/// 空闲看门狗:到期释放断言后线程退出;下一次 touch 会重建。轮询粒度 15s,对释放
/// 时刻的精度要求不高(断言多持有几秒无害)。
fn watchdog() {
    loop {
        std::thread::sleep(Duration::from_secs(15));
        let mut st = state().lock().unwrap();
        if Instant::now() >= st.deadline {
            if let Some(id) = st.assertion.take() {
                unsafe { IOPMAssertionRelease(id) };
            }
            st.watchdog_alive = false;
            return;
        }
    }
}
