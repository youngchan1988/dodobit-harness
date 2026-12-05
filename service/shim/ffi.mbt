// Raw C FFI surface of the worker shim (native target only). The worker
// process is single-threaded and synchronous — the harness ABI was designed
// for exactly that shape (see `abi/host.mbt`) — so the shim is plain blocking
// C: wall-clock time and one loopback TCP connection to the host's seam
// server. Everything richer (fs, processes, network) lives in the async host.

///|
extern "C" fn shim_ffi_init() -> Unit = "dodobit_shim_init"

///|
extern "C" fn shim_ffi_now_ms() -> Int64 = "dodobit_shim_now_ms"

///|
/// Connect to 127.0.0.1:port; returns the fd or -1.
extern "C" fn shim_ffi_tcp_connect(port : Int32) -> Int32 = "dodobit_shim_tcp_connect"

///|
/// Send `len` bytes of `data`; returns len or -1.
#borrow(data)
extern "C" fn shim_ffi_tcp_send_all(
  fd : Int32,
  data : Bytes,
  len : Int32,
) -> Int32 = "dodobit_shim_tcp_send_all"

///|
/// Read one newline-terminated line into `buf` (newline stripped); returns
/// the byte count, -1 on EOF/error, -2 when the line exceeds `max`.
#borrow(buf)
extern "C" fn shim_ffi_tcp_recv_line(
  fd : Int32,
  buf : FixedArray[Byte],
  max : Int32,
) -> Int32 = "dodobit_shim_tcp_recv_line"

///|
extern "C" fn shim_ffi_tcp_close(fd : Int32) -> Unit = "dodobit_shim_tcp_close"

///|
/// Read one newline-terminated line from stdin (newline stripped); returns
/// the byte count, -1 on EOF, -2 on overflow.
#borrow(buf)
extern "C" fn shim_ffi_stdin_line(
  buf : FixedArray[Byte],
  max : Int32,
) -> Int32 = "dodobit_shim_stdin_line"

///|
/// Write raw bytes to a descriptor (stdout=1 / stderr=2); returns len or -1.
#borrow(data)
extern "C" fn shim_ffi_write_all(
  fd : Int32,
  data : Bytes,
  len : Int32,
) -> Int32 = "dodobit_shim_write_all"
