//! Small shared helpers.

use sha2::{Digest, Sha256};

/// Lowercase hex SHA-256 of `bytes` (attachment ids and observation hashes).
pub(crate) fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}
