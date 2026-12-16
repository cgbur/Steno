//! Single-window bridge. Input strings are borrowed for the call only.
mod history;
mod pair_demo;
pub use history::{st_history, st_history_open};
pub use pair_demo::st_pair_demo;
use serde_json::json;
use std::{
    ffi::{c_char, CStr, CString},
    sync::{LazyLock, Mutex},
};
use steno_core::{Kind, Session};
static SESSION: LazyLock<Mutex<Session>> = LazyLock::new(Default::default);
#[no_mangle]
pub extern "C" fn st_probe() -> bool {
    steno_relay::probe()
}
#[no_mangle]
pub extern "C" fn st_reset() {
    *SESSION.lock().unwrap() = Session::default()
}
#[no_mangle]
pub extern "C" fn st_end() {
    SESSION.lock().unwrap().end()
}
#[no_mangle]
pub extern "C" fn st_ms() -> u64 {
    SESSION.lock().unwrap().elapsed()
}
#[no_mangle]
pub extern "C" fn st_redact(id: u64) {
    SESSION.lock().unwrap().redact(id)
}
/// # Safety
/// text must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn st_add(text: *const c_char, speech: bool, ms: u64) {
    SESSION.lock().unwrap().add(
        &CStr::from_ptr(text).to_string_lossy(),
        speech.then_some(ms),
    );
}
/// # Safety
/// query must be a valid NUL-terminated string. Release result with st_free.
#[no_mangle]
pub unsafe extern "C" fn st_rows(query: *const c_char) -> *mut c_char {
    let rows: Vec<_> = SESSION
        .lock()
        .unwrap()
        .search(&CStr::from_ptr(query).to_string_lossy())
        .map(|e| json!({"id":e.id,"ms":e.ms,"unixMS":e.unix_ms,"pending":e.pending,"speech":e.kind==Kind::Speech,"text":e.text}))
        .collect();
    CString::new(json!(rows).to_string()).unwrap().into_raw()
}
/// # Safety
/// Pass a live st_rows result exactly once.
#[no_mangle]
pub unsafe extern "C" fn st_free(ptr: *mut c_char) {
    drop(CString::from_raw(ptr))
}

#[no_mangle]
pub extern "C" fn st_begin(ms: u64) -> u64 {
    SESSION.lock().unwrap().begin_phrase(ms).unwrap_or(0)
}
/// # Safety
/// text must be a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn st_finish(id: u64, text: *const c_char) {
    SESSION
        .lock()
        .unwrap()
        .finish_phrase(id, &CStr::from_ptr(text).to_string_lossy());
}

/// # Safety
/// Input must be a NUL-terminated UTF-8 command. Free replies with st_free.
/// Execute off the UI thread. Never log commands or responses.
#[no_mangle]
pub unsafe extern "C" fn st_nearby(input: *const c_char) -> *mut c_char {
    use steno_peer::nearby::Nearby;
    static CONNECTION: LazyLock<Mutex<Nearby>> = LazyLock::new(Default::default);
    if input.is_null() {
        return std::ptr::null_mut();
    }
    let bytes = CStr::from_ptr(input).to_bytes();
    if bytes.len() > 8192 {
        return std::ptr::null_mut();
    }
    let value = serde_json::from_slice(bytes)
        .ok()
        .and_then(|cmd| Some(CONNECTION.lock().ok()?.request(cmd)));
    value
        .and_then(|v| CString::new(v.to_string()).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}
