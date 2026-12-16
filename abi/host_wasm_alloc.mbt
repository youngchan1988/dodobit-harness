// Host-allocation helpers for the non-GC wasm embedders.
//
// On `--target wasm` the host cannot build MoonBit heap objects itself, so the
// module exports two primitives: allocate a byte buffer the host may fill, and
// turn that buffer into a real MoonBit String (the host then passes the String
// pointer to an abi_* export, or returns it from a host import). This keeps
// allocation inside the MoonBit runtime, where the object layout is valid.
//
// Excluded from wasm-gc and native builds (`#cfg`), so the JS-hosted core and
// the native service are untouched.

///|
/// Allocate a zero-filled UTF-8 byte buffer of `len` bytes for the host.
#cfg(target="wasm")
pub fn abi_host_alloc_bytes(len : Int) -> Bytes {
  Bytes::from_fixedarray(FixedArray::make(len, b'\x00'))
}

///|
/// Decode a host-filled UTF-8 buffer into a MoonBit String.
#cfg(target="wasm")
pub fn abi_host_bytes_to_string(bytes : Bytes) -> String {
  @utf8.decode_lossy(bytes)
}
