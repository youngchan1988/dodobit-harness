//! MoonBit object marshalling over the core's linear memory.
//!
//! The non-GC core lays objects out as `[header i32][length i32][payload]` and
//! passes the *payload* pointer across the boundary:
//! - `String` payload = UTF-16LE code units, length in code units.
//! - `Bytes` payload = UTF-8 bytes, length in bytes.
//!
//! The host never allocates these objects itself: it fills a `Bytes` buffer
//! obtained from the exported `abi_host_alloc_bytes` and asks
//! `abi_host_bytes_to_string` to produce a real `String` (see `host.rs`).

use wasmtime::{AsContext, AsContextMut, Memory};

/// Reads a MoonBit `String` (UTF-16LE) at `ptr`.
pub(crate) fn read_utf16(store: impl AsContext, memory: &Memory, ptr: u32) -> String {
    if ptr == 0 {
        return String::new();
    }
    let data = memory.data(store.as_context());
    let Some(length) = read_u32(data, ptr.wrapping_sub(4)) else {
        return String::new();
    };
    let mut units = Vec::with_capacity(length as usize);
    for i in 0..length {
        let offset = ptr as usize + i as usize * 2;
        let Some(pair) = data.get(offset..offset + 2) else {
            break;
        };
        units.push(u16::from_le_bytes([pair[0], pair[1]]));
    }
    String::from_utf16_lossy(&units)
}

/// Reads a MoonBit `Bytes` (UTF-8) at `ptr`.
pub(crate) fn read_utf8(store: impl AsContext, memory: &Memory, ptr: u32) -> String {
    if ptr == 0 {
        return String::new();
    }
    let data = memory.data(store.as_context());
    let Some(length) = read_u32(data, ptr.wrapping_sub(4)) else {
        return String::new();
    };
    let start = ptr as usize;
    let end = start.saturating_add(length as usize).min(data.len());
    String::from_utf8_lossy(&data[start..end]).into_owned()
}

/// Writes raw bytes at `ptr` (inside a host-allocated `Bytes`).
pub(crate) fn write_bytes(
    mut store: impl AsContextMut,
    memory: &Memory,
    ptr: u32,
    bytes: &[u8],
) -> Result<(), wasmtime::Error> {
    memory
        .write(&mut store, ptr as usize, bytes)
        .map_err(|error| wasmtime::Error::msg(error.to_string()))
}

fn read_u32(data: &[u8], offset: u32) -> Option<u32> {
    let offset = offset as usize;
    let slice = data.get(offset..offset + 4)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]))
}
