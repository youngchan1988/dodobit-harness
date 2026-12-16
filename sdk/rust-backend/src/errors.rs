//! Error type: every failed `abi_*` envelope becomes a [`HarnessError`].
//!
//! The envelope error string doubles as the code (like the TypeScript
//! backend), so `code` is the raw message and `message` adds context.

use std::fmt;

/// A harness ABI failure (`{ok:false, error}`) or a runtime failure
/// (worker gone, wasm trap, closed backend).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnessError {
    /// The envelope `error` string (doubles as the code) or runtime message.
    pub message: String,
}

impl HarnessError {
    pub fn new(message: impl Into<String>) -> Self {
        Self { message: message.into() }
    }

    /// The error string from an `{ok:false, error}` envelope.
    pub fn from_envelope(error: Option<&serde_json::Value>) -> Self {
        match error {
            Some(serde_json::Value::String(text)) => Self::new(text.clone()),
            Some(other) => Self::new(other.to_string()),
            None => Self::new("unknown harness error"),
        }
    }

    pub fn code(&self) -> &str {
        &self.message
    }
}

impl fmt::Display for HarnessError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for HarnessError {}

impl From<wasmtime::Error> for HarnessError {
    fn from(error: wasmtime::Error) -> Self {
        Self::new(error.to_string())
    }
}

impl From<std::io::Error> for HarnessError {
    fn from(error: std::io::Error) -> Self {
        Self::new(error.to_string())
    }
}

impl From<serde_json::Error> for HarnessError {
    fn from(error: serde_json::Error) -> Self {
        Self::new(error.to_string())
    }
}
