// The host seams: the wasm module is embedded by the dodobit-desktop Node
// service, which instantiates it with the `host` import object (see
// `host_wasm.mbt`, wasm backends only). The native service's worker process
// builds the same crossings itself and boots through `abi_init_with_io`.
// Every crossing is a JSON string; the ABI never leaks MoonBit GC structs.

///|
/// Every host crossing, as one record.
///
/// The wasm imports resolve only inside the embedding host module: a bare or
/// test build has no `host` import object and fails to instantiate as soon as
/// one of them is linked. So nothing below this file calls an import
/// directly. The wasm-path `abi_init` (in `host_wasm.mbt`) takes
/// `host_io_real()`; the rest of the ABI reads the crossings off this record,
/// which lets whitebox tests drive the whole surface (`build_world`, the
/// mount paths, `abi_fork_session`, restore) with in-memory fakes and no host
/// module at all.
///
/// The record is `pub(all)` so the native service's worker process can build
/// its own instance (seams backed by the host process over a socket) and boot
/// the world through `abi_init_with_io`; the wasm path stays `abi_init`.
pub(all) struct HostIo {
  emit : (String) -> Unit
  llm_request : (String) -> String
  now_ms : () -> Int64
  read_session_file : (String) -> String
  write_session_file : (String, String) -> Unit
  append_session_file : (String, String) -> Unit
  list_session_ids : (String) -> String
  remove_session_file : (String) -> Unit
  decision_request : (String) -> String
  exec : (String) -> String
}
