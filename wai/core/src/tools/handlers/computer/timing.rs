//! 动作分帧计时:一次 `get_app_state` 到底慢在哪一段(settle / AX 遍历 / 截图 /
//! 视觉兜底 / 编码 / base64)。动作全程跑在 `spawn_blocking` 的单线程内,故用线程本地
//! 累加,`observe` 取走挂到事件流的 `timings` 字段。

use std::cell::RefCell;
use std::time::Instant;

thread_local! {
    /// 保持插入顺序 = 管线先后顺序,读日志时不用再排。
    static STAGES: RefCell<Vec<(&'static str, u64)>> = const { RefCell::new(Vec::new()) };
}

/// 计时守卫:drop 时把本段耗时累加进分帧表(同名多次调用累加,如多窗口遍历)。
pub(crate) struct Stage {
    name: &'static str,
    at: Instant,
}

impl Drop for Stage {
    fn drop(&mut self) {
        add(self.name, self.at.elapsed().as_millis() as u64);
    }
}

/// 计一段耗时:`let _t = timing::start("capture");`,守卫出作用域即记账。
pub(crate) fn start(name: &'static str) -> Stage {
    Stage {
        name,
        at: Instant::now(),
    }
}

/// 记一个非时间的量(如上行载荷 KB),与耗时同表输出;字段名自带单位后缀以免歧义。
pub(crate) fn note(name: &'static str, value: u64) {
    add(name, value);
}

fn add(name: &'static str, value: u64) {
    STAGES.with(|s| {
        let mut v = s.borrow_mut();
        match v.iter_mut().find(|(n, _)| *n == name) {
            Some((_, acc)) => *acc += value,
            None => v.push((name, value)),
        }
    });
}

/// 动作开始时清表:上一动作若提前返回没取走,不让它的残留串到本次。
pub(crate) fn reset() {
    STAGES.with(|s| s.borrow_mut().clear());
}

/// 取走本次动作的分帧表;无分帧(纯动作类)返回 None。
pub(crate) fn take() -> Option<serde_json::Value> {
    STAGES.with(|s| {
        let v = std::mem::take(&mut *s.borrow_mut());
        (!v.is_empty()).then(|| {
            serde_json::Value::Object(
                v.into_iter()
                    .map(|(k, value)| (k.to_string(), serde_json::json!(value)))
                    .collect(),
            )
        })
    })
}

#[cfg(test)]
mod tests {
    use super::note;
    use super::reset;
    use super::start;
    use super::take;

    #[test]
    fn same_stage_accumulates_and_take_clears() {
        reset();
        drop(start("capture"));
        drop(start("capture"));
        note("payload_kb", 34);
        let v = take().expect("有分帧");
        assert!(v["capture"].is_u64());
        assert_eq!(v["payload_kb"], 34);
        assert!(take().is_none(), "take 之后必须清空");
    }
}
