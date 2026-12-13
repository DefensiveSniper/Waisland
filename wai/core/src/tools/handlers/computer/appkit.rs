//! 按需加载 AppKit 并按名查类:内核二进制不链接 AppKit,用到 NSPasteboard/NSEvent 时才 dlopen。

use std::ffi::CStr;
use std::sync::OnceLock;

use objc2::runtime::AnyClass;

fn loaded() -> bool {
    static LOADED: OnceLock<bool> = OnceLock::new();
    *LOADED.get_or_init(|| {
        let path = c"/System/Library/Frameworks/AppKit.framework/AppKit";
        !unsafe { libc::dlopen(path.as_ptr(), libc::RTLD_LAZY) }.is_null()
    })
}

pub(crate) fn class(name: &CStr) -> Result<&'static AnyClass, String> {
    if !loaded() {
        return Err("AppKit is unavailable".to_string());
    }
    AnyClass::get(name).ok_or_else(|| format!("class {name:?} not found"))
}
