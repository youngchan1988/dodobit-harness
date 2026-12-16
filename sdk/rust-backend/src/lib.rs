//! Typed interfaces over the harness wasm core.
//!
//! [`HarnessBackend::start`] loads the core (a wasm module built from this
//! repository's `abi` package) in a dedicated thread, implements the blocking
//! host seams in Rust, and exposes the `abi_*` exports as ordinary methods.
//!
//! ```no_run
//! use harness_backend::{HarnessBackend, HarnessOptions};
//!
//! # fn main() -> Result<(), Box<dyn std::error::Error>> {
//! let backend = HarnessBackend::start(HarnessOptions::default())?;
//! let status = backend.status()?;
//! println!("{} sessions", status.sessions);
//! backend.close();
//! # Ok(())
//! # }
//! ```

mod backend;
pub mod errors;
pub mod runtime;
pub mod types;

pub use backend::{HarnessBackend, HarnessOptions, Subscription};
pub use errors::HarnessError;
pub use types::*;
