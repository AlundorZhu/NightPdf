//! Log callback into Swift; Rust panics are reported through it as errors.

use std::sync::{Arc, Once, PoisonError, RwLock};

pub const ERROR: i32 = 2;

/// Where the core's messages go (the app's unified log). Called from any thread, pool threads
/// and the panic hook included, so it must not block, take app locks or call into the core.
#[uniffi::export(with_foreign)]
pub trait LogSink: Send + Sync {
    fn log(&self, level: u8, message: String);
}

static SINK: RwLock<Option<Arc<dyn LogSink>>> = RwLock::new(None);
static HOOK: Once = Once::new();

pub fn set_sink(sink: Arc<dyn LogSink>) {
    *SINK.write().unwrap_or_else(PoisonError::into_inner) = Some(sink);
    install_hook();
}

fn install_hook() {
    HOOK.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            error(&format!("panic: {info}"));
            previous(info);
        }));
    });
}

pub fn log(level: i32, message: &str) {
    // Out of the lock before the call, so a sink that panics can't poison or deadlock it.
    let sink = SINK.read().unwrap_or_else(PoisonError::into_inner).clone();
    if let Some(sink) = sink {
        sink.log(level.clamp(0, u8::MAX as i32) as u8, message.to_owned());
    }
}

pub fn error(message: &str) {
    log(ERROR, message);
}
