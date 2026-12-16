//! In-process runtime behind the facade: the wasm host thread and the
//! marshalling helpers it uses.

pub(crate) mod attachments;
pub(crate) mod exec;
pub(crate) mod host;
pub(crate) mod llm;
pub(crate) mod strings;
pub(crate) mod util;
