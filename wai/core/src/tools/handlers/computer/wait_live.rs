use core_foundation::base::TCFType;
use core_foundation::string::CFString;
use core_foundation_sys::array::CFArrayGetCount;
use core_foundation_sys::array::CFArrayGetTypeID;
use core_foundation_sys::array::CFArrayGetValueAtIndex;
use core_foundation_sys::array::CFArrayRef;
use core_foundation_sys::base::CFRelease;
use core_foundation_sys::base::CFRetain;
use core_foundation_sys::base::CFTypeRef;
use core_foundation_sys::string::CFStringRef;
use serde::Serialize;
use std::collections::HashSet;
use std::os::raw::c_void;
use std::time::Instant;

pub(crate) type AxRef = *const c_void;
type AxError = i32;

const AX_ERROR_ATTRIBUTE_UNSUPPORTED: AxError = -25205;
const AX_ERROR_NO_VALUE: AxError = -25212;
const MAX_NODES: usize = 900;
const MAX_DEPTH: usize = 40;

#[link(name = "ApplicationServices", kind = "framework")]
unsafe extern "C" {
    fn AXUIElementCreateApplication(pid: i32) -> AxRef;
    fn AXUIElementCopyAttributeNames(element: AxRef, names: *mut CFArrayRef) -> AxError;
    fn AXUIElementSetMessagingTimeout(element: AxRef, seconds: f32) -> AxError;
    fn _AXUIElementGetWindow(element: AxRef, window: *mut u32) -> AxError;
    fn AXUIElementCopyAttributeValue(
        element: AxRef,
        attribute: CFStringRef,
        value: *mut CFTypeRef,
    ) -> AxError;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFBooleanGetValue(boolean: CFTypeRef) -> u8;
    fn CFGetTypeID(cf: CFTypeRef) -> usize;
    fn CFStringGetTypeID() -> usize;
    fn CFBooleanGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFNumberGetValue(number: CFTypeRef, the_type: isize, value_ptr: *mut c_void) -> u8;
}

struct OwnedAx(AxRef);

impl Drop for OwnedAx {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0 as CFTypeRef) };
    }
}

#[derive(Debug, Serialize)]
pub(crate) struct ElementMatch {
    pub(crate) role: String,
    pub(crate) label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) value: Option<String>,
}

enum Attr {
    Value(CFTypeRef),
    Absent,
}

unsafe fn copy_attr(element: AxRef, name: &str, deadline: Instant) -> Result<Attr, String> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err("live AX observation exceeded its deadline".into());
    }
    if element.is_null() {
        return Err("live AX target is unavailable".into());
    }
    let timeout = remaining.as_secs_f32().min(0.1).max(0.001);
    if unsafe { AXUIElementSetMessagingTimeout(element, timeout) } != 0 {
        return Err("could not bound the AX read timeout".into());
    }
    let key = CFString::new(name);
    let mut value: CFTypeRef = std::ptr::null();
    let error =
        unsafe { AXUIElementCopyAttributeValue(element, key.as_concrete_TypeRef(), &mut value) };
    unsafe { AXUIElementSetMessagingTimeout(element, 0.0) };
    match error {
        0 if !value.is_null() => Ok(Attr::Value(value)),
        0 => Err(format!("AX returned a null {name} value")),
        AX_ERROR_ATTRIBUTE_UNSUPPORTED | AX_ERROR_NO_VALUE => Ok(Attr::Absent),
        other => Err(format!("failed to read {name} (AXError {other})")),
    }
}

unsafe fn string_attr(
    element: AxRef,
    name: &str,
    deadline: Instant,
) -> Result<Option<String>, String> {
    let Attr::Value(value) = (unsafe { copy_attr(element, name, deadline) })? else {
        return Ok(None);
    };
    if unsafe { CFGetTypeID(value) } != unsafe { CFStringGetTypeID() } {
        unsafe { CFRelease(value) };
        return Ok(None);
    }
    Ok(Some(
        unsafe { CFString::wrap_under_create_rule(value as CFStringRef) }.to_string(),
    ))
}

unsafe fn attribute_names(element: AxRef, deadline: Instant) -> Result<HashSet<String>, String> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if element.is_null() || remaining.is_zero() {
        return Err("attribute discovery has no live target or observation budget".into());
    }
    let timeout = remaining.as_secs_f32().clamp(0.001, 0.1);
    if unsafe { AXUIElementSetMessagingTimeout(element, timeout) } != 0 {
        return Err("could not bound attribute discovery timeout".into());
    }
    let mut names: CFArrayRef = std::ptr::null();
    let error = unsafe { AXUIElementCopyAttributeNames(element, &mut names) };
    unsafe { AXUIElementSetMessagingTimeout(element, 0.0) };
    if error != 0 || names.is_null() {
        return Err(format!("attribute discovery failed (AXError {error})"));
    }
    let mut supported = HashSet::new();
    for index in 0..unsafe { CFArrayGetCount(names) } {
        let name = unsafe { CFArrayGetValueAtIndex(names, index) };
        if !name.is_null() && unsafe { CFGetTypeID(name) } == unsafe { CFStringGetTypeID() } {
            supported
                .insert(unsafe { CFString::wrap_under_get_rule(name as CFStringRef) }.to_string());
        }
    }
    unsafe { CFRelease(names as CFTypeRef) };
    Ok(supported)
}

pub(crate) unsafe fn value_text(
    element: AxRef,
    deadline: Instant,
) -> Result<Option<String>, String> {
    let names = unsafe { attribute_names(element, deadline) }?;
    if names.contains("AXSubrole")
        && unsafe { string_attr(element, "AXSubrole", deadline) }?.as_deref()
            == Some("AXSecureTextField")
    {
        return Err("secure field values are not observable".into());
    }
    if !names.contains("AXValue") {
        return Ok(None);
    }
    unsafe { read_value(element, deadline) }
}

unsafe fn read_value(element: AxRef, deadline: Instant) -> Result<Option<String>, String> {
    let Attr::Value(value) = (unsafe { copy_attr(element, "AXValue", deadline) })? else {
        return Ok(None);
    };
    let value_type = unsafe { CFGetTypeID(value) };
    let out = if value_type == unsafe { CFStringGetTypeID() } {
        Some(unsafe { CFString::wrap_under_get_rule(value as CFStringRef) }.to_string())
    } else if value_type == unsafe { CFNumberGetTypeID() } {
        let mut number = 0.0f64;
        let ok = unsafe { CFNumberGetValue(value, 13, &mut number as *mut f64 as *mut c_void) };
        if ok == 0 {
            unsafe { CFRelease(value) };
            return Err("failed to decode AXValue number".to_string());
        }
        Some(format!("{number}"))
    } else if value_type == unsafe { CFBooleanGetTypeID() } {
        Some((unsafe { CFBooleanGetValue(value) } != 0).to_string())
    } else {
        None
    };
    unsafe { CFRelease(value) };
    Ok(out)
}

unsafe fn children(
    element: AxRef,
    attribute: &str,
    deadline: Instant,
) -> Result<Vec<OwnedAx>, String> {
    let Attr::Value(value) = (unsafe { copy_attr(element, attribute, deadline) })? else {
        return Ok(Vec::new());
    };
    if unsafe { CFGetTypeID(value) } != unsafe { CFArrayGetTypeID() } {
        unsafe { CFRelease(value) };
        return Err("AXChildren was not an array".to_string());
    }
    let array = value as CFArrayRef;
    let count = unsafe { CFArrayGetCount(array) };
    let mut out = Vec::with_capacity(count as usize);
    for index in 0..count {
        let child = unsafe { CFArrayGetValueAtIndex(array, index) } as AxRef;
        if !child.is_null() {
            unsafe { CFRetain(child as CFTypeRef) };
            out.push(OwnedAx(child));
        }
    }
    unsafe { CFRelease(value) };
    Ok(out)
}

pub(crate) unsafe fn find_element(
    window: AxRef,
    query: &str,
    deadline: Instant,
) -> Result<Option<ElementMatch>, String> {
    let terms = query
        .split_whitespace()
        .map(str::to_lowercase)
        .collect::<Vec<_>>();
    unsafe { CFRetain(window as CFTypeRef) };
    let mut stack = vec![(OwnedAx(window), 0usize)];
    let mut visited = 0usize;
    let identifier_query = query.strip_prefix("id:").map(str::trim);
    let mut observation_error = None;

    while let Some((element, depth)) = stack.pop() {
        if visited >= MAX_NODES || depth >= MAX_DEPTH {
            return Err("live AX search exceeded its node or depth limit".into());
        }
        visited += 1;
        // 可选元数据只读取节点声明支持的属性；已声明属性的读取错误仍返回未观察。
        let names = unsafe { attribute_names(element.0, deadline) }?;
        let text = |name: &str| {
            if names.contains(name) {
                unsafe { string_attr(element.0, name, deadline) }
            } else {
                Ok(None)
            }
        };
        let role = text("AXRole")?.ok_or("live AX node has no readable role")?;
        let subrole = text("AXSubrole")?;
        if role.contains("SecureTextField") || subrole.as_deref() == Some("AXSecureTextField") {
            continue;
        }
        let matched = (|| -> Result<Option<ElementMatch>, String> {
            let identifier = text("AXIdentifier")?;
            let mut evidence = ElementMatch {
                role,
                label: String::new(),
                identifier,
                value: None,
            };
            // 标识符查询仅依赖身份属性，装饰性文本的读取失败不影响身份判定。
            if let Some(expected) = identifier_query {
                return Ok((evidence.identifier.as_deref() == Some(expected)).then_some(evidence));
            }
            let matches = |item: &ElementMatch| {
                let searchable = format!(
                    "{} {} {} {}",
                    item.role,
                    item.label,
                    item.identifier.as_deref().unwrap_or_default(),
                    item.value.as_deref().unwrap_or_default()
                )
                .to_lowercase();
                terms.iter().all(|term| searchable.contains(term))
            };
            if matches(&evidence) {
                return Ok(Some(evidence));
            }
            evidence.label = text("AXTitle")?.unwrap_or_default();
            if matches(&evidence) {
                return Ok(Some(evidence));
            }
            evidence.value = if names.contains("AXValue") {
                unsafe { read_value(element.0, deadline) }?
            } else {
                None
            };
            if matches(&evidence) {
                return Ok(Some(evidence));
            }
            let description = text("AXDescription")?.unwrap_or_default();
            evidence.label = format!("{} {}", evidence.label, description)
                .trim()
                .to_string();
            Ok(matches(&evidence).then_some(evidence))
        })();
        match matched {
            Ok(Some(element)) => return Ok(Some(element)),
            Ok(None) => {}
            // 其他节点仍可能提供存在证据；整树无匹配时保留读取失败，不能推断不存在。
            Err(error) => {
                observation_error.get_or_insert(error);
            }
        }
        if names.contains("AXChildren") {
            for child in unsafe { children(element.0, "AXChildren", deadline) }? {
                stack.push((child, depth + 1));
            }
        }
    }
    match observation_error {
        Some(error) => Err(error),
        None => Ok(None),
    }
}

/// 只读取绑定窗口，窗口消失不会切换到同进程的其他窗口。
pub(crate) unsafe fn find_in_window(
    pid: i32,
    expected_window_id: u32,
    query: &str,
    deadline: Instant,
) -> Result<Option<ElementMatch>, String> {
    let app = unsafe { AXUIElementCreateApplication(pid) };
    if app.is_null() {
        return Err("target application is unavailable".into());
    }
    let app = OwnedAx(app);
    for window in unsafe { children(app.0, "AXWindows", deadline) }? {
        let Ok(id) = (unsafe { window_id(window.0, deadline) }) else {
            continue;
        };
        if id == expected_window_id {
            return unsafe { find_element(window.0, query, deadline) };
        }
    }
    Err("the bound AX window is unavailable".into())
}

/// 窗口身份查询共享条件读取的截止时间。
pub(crate) unsafe fn window_id(element: AxRef, deadline: Instant) -> Result<u32, String> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err("window lookup exceeded its observation deadline".into());
    }
    let timeout = remaining.as_secs_f32().min(0.1).max(0.001);
    if unsafe { AXUIElementSetMessagingTimeout(element, timeout) } != 0 {
        return Err("could not bound the window lookup timeout".into());
    }
    let mut id = 0;
    let error = unsafe { _AXUIElementGetWindow(element, &mut id) };
    unsafe { AXUIElementSetMessagingTimeout(element, 0.0) };
    if error != 0 {
        return Err(format!("window identity is unavailable (AXError {error})"));
    }
    if id == 0 {
        return Err("target has no window identity".into());
    }
    Ok(id)
}
