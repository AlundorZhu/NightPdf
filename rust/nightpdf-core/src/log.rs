//! Log callback into Swift; Rust panics are reported through it as errors.

use std::sync::{Once, RwLock};

pub type LogFn = unsafe extern "C" fn(level: i32, utf8: *const u8, len: usize);

pub const ERROR: i32 = 2;

static LOG: RwLock<Option<LogFn>> = RwLock::new(None);
static HOOK: Once = Once::new();

pub fn set(f: Option<LogFn>) {
    *LOG.write().unwrap_or_else(|e| e.into_inner()) = f;
    HOOK.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            error(&format!("panic: {info}"));
            previous(info);
        }));
    });
}

pub fn log(level: i32, message: &str) {
    let installed = *LOG.read().unwrap_or_else(|e| e.into_inner());
    if let Some(f) = installed {
        unsafe { f(level, message.as_ptr(), message.len()) };
    }
}

pub fn error(message: &str) {
    log(ERROR, message);
}
