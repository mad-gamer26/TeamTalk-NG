//! `ownmonitor.h`, for the app: blocking calls that answer in JSON. Call
//! them off the main thread, one at a time per handle.

mod mp3;
mod error;
mod stream;
mod tunnel;

use std::ffi::{CStr, CString, c_char};

use error::ServiceError;
use serde_json::{Value, json};
use stream::EventStream;
use tunnel::{PairedMonitor, Tunnel};

/// # Safety
/// `s` is null or a C string.
unsafe fn text(s: *const c_char) -> String {
    if s.is_null() {
        return String::new();
    }
    // SAFETY: the caller's promise.
    unsafe { CStr::from_ptr(s) }.to_string_lossy().into_owned()
}

fn answer(v: &Value) -> *mut c_char {
    CString::new(v.to_string()).unwrap_or_default().into_raw()
}

fn failure(e: &ServiceError) -> Value {
    let status = match e {
        ServiceError::Refused { status, .. } => *status,
        _ => 0,
    };
    json!({ "status": status, "error": e.to_string() })
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn key(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 || !s.is_ascii() {
        return None;
    }
    let mut k = [0; 32];
    for (i, b) in k.iter_mut().enumerate() {
        *b = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(k)
}

/// # Safety
/// `s` came from this library and isn't used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_free(s: *mut c_char) {
    if !s.is_null() {
        // SAFETY: the caller's promise.
        drop(unsafe { CString::from_raw(s) });
    }
}

/// # Safety
/// The arguments are C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_pair(relay: *const c_char, code: *const c_char, phone: *const c_char) -> *mut c_char {
    // SAFETY: the caller's promise.
    let (relay, code, phone) = unsafe { (text(relay), text(code), text(phone)) };
    let mine = tunnel::new_phone_key();
    answer(&match tunnel::pair(&relay, &code, &phone, &mine) {
        Ok(m) => json!({ "status": 200, "body": {
            "monitorID": m.monitor_id, "name": m.name, "monitorKey": hex(&m.monitor_key), "phoneKey": hex(&mine) } }),
        Err(e) => failure(&e),
    })
}

/// # Safety
/// The arguments are C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_open(
    relay: *const c_char,
    monitor: *const c_char,
    monitor_key: *const c_char,
    phone_key: *const c_char,
) -> *mut Tunnel {
    // SAFETY: the caller's promise.
    let (relay, id, mk, pk) = unsafe { (text(relay), text(monitor), text(monitor_key), text(phone_key)) };
    let (Some(monitor_key), Some(phone_key)) = (key(&mk), key(&pk)) else {
        return std::ptr::null_mut();
    };
    let m = PairedMonitor { monitor_id: id, name: String::new(), monitor_key };
    Box::into_raw(Box::new(Tunnel::new(&relay, m, &phone_key)))
}

/// # Safety
/// `t` came from `ownmonitor_open` and isn't used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_close(t: *mut Tunnel) {
    if !t.is_null() {
        // SAFETY: the caller's promise.
        drop(unsafe { Box::from_raw(t) });
    }
}

/// # Safety
/// `t` came from `ownmonitor_open`; the others are C strings (`body` may be null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_call(
    t: *mut Tunnel,
    method: *const c_char,
    path: *const c_char,
    body: *const c_char,
) -> *mut c_char {
    // SAFETY: the caller's promise.
    let (method, path, body) = unsafe { (text(method), text(path), text(body)) };
    // SAFETY: the caller's promise.
    let Some(t) = (unsafe { t.as_mut() }) else {
        return answer(&json!({ "status": 0, "error": "This pairing can't be read. Pair your Monitor again." }));
    };
    let r = if method == "HELLO" { t.hello() } else { t.call(&method, &path, serde_json::from_str(&body).ok()) };
    answer(&match r {
        Ok(body) => json!({ "status": 200, "body": body }),
        Err(e) => failure(&e),
    })
}

/// # Safety
/// `t` came from `ownmonitor_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_events(t: *mut Tunnel, since: i64) -> *mut EventStream {
    // SAFETY: the caller's promise.
    match unsafe { t.as_ref() }.map(|t| t.open_events((since >= 0).then_some(since))) {
        Some(Ok(s)) => Box::into_raw(Box::new(s)),
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// `s` came from `ownmonitor_events`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_next(s: *mut EventStream) -> *mut c_char {
    // SAFETY: the caller's promise.
    match unsafe { s.as_mut() }.map(EventStream::receive) {
        Some(Ok(Some(m))) => answer(&m),
        Some(Ok(None)) => CString::default().into_raw(),
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// `s` came from `ownmonitor_events` and isn't used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ownmonitor_events_close(s: *mut EventStream) {
    if !s.is_null() {
        // SAFETY: the caller's promise.
        drop(unsafe { Box::from_raw(s) });
    }
}

/// # Safety
/// Both are C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ttng_wav_to_mp3(wav: *const c_char, mp3: *const c_char) -> i32 {
    // SAFETY: the caller's promise.
    let (wav, mp3) = unsafe { (text(wav), text(mp3)) };
    mp3::wav_to_mp3(wav.as_ref(), mp3.as_ref()).is_ok().into()
}
