// MoonBit wrapper over the shim FFI: one blocking loopback connection with
// UTF-8 line framing. Every worker seam (fs / exec / llm / decision) speaks
// through this; the protocol lines come from `service/proto`.

///|
/// Maximum protocol line the seam reader will accept (LLM requests carry the
/// whole conversation context; 64 MiB is a generous ceiling).
const SHIM_MAX_LINE : Int32 = 67_108_864

///|
/// One blocking seam connection. Created once per worker process.
pub struct ShimConn {
  priv fd : Int32
  priv buf : FixedArray[Byte]
}

///|
/// Connect to the host's seam server. `None` when the connection is refused
/// (the host is gone — the worker exits).
pub fn ShimConn::connect(port : Int32) -> ShimConn? {
  let fd = shim_ffi_tcp_connect(port)
  if fd < 0 {
    None
  } else {
    Some({ fd, buf: FixedArray::make(SHIM_MAX_LINE, b'\x00') })
  }
}

///|
pub fn ShimConn::close(self : ShimConn) -> Unit {
  shim_ffi_tcp_close(self.fd)
}

///|
/// Send one UTF-8 line (newline appended). `false` on failure.
pub fn ShimConn::send_line(self : ShimConn, text : String) -> Bool {
  let payload = @utf8.encode(text)
  let newline : Bytes = b"\n"
  let sent = shim_ffi_tcp_send_all(self.fd, payload, payload.length())
  let sent_nl = shim_ffi_tcp_send_all(self.fd, newline, 1)
  sent >= 0 && sent_nl >= 0
}

///|
/// Read one UTF-8 line. `None` on EOF/connection failure.
pub fn ShimConn::recv_line(self : ShimConn) -> String? {
  let length = shim_ffi_tcp_recv_line(self.fd, self.buf, SHIM_MAX_LINE)
  if length < 0 {
    None
  } else {
    let bytes = Bytes::from_fixedarray(self.buf, len=length)
    Some(@utf8.decode_lossy(bytes.clamped_view()))
  }
}

///|
/// Wall-clock milliseconds (the `host_now_ms` seam).
pub fn shim_now_ms() -> Int64 {
  shim_ffi_now_ms()
}

///|
/// Install SIGPIPE-ignoring etc. Call once at worker boot.
pub fn shim_init() -> Unit {
  shim_ffi_init()
}

///|
/// Buffered stdin line reader (the control channel: host → worker).
pub struct ShimStdin {
  priv buf : FixedArray[Byte]
}

///|
pub fn ShimStdin::new() -> ShimStdin {
  // Control lines are one ABI call at a time; 32 MiB covers any parts payload.
  { buf: FixedArray::make(33_554_432, b'\x00') }
}

///|
/// Read one UTF-8 line. `None` on EOF (host closed stdin — shut down).
pub fn ShimStdin::read_line(self : ShimStdin) -> String? {
  let length = shim_ffi_stdin_line(self.buf, self.buf.length())
  if length < 0 {
    None
  } else {
    let bytes = Bytes::from_fixedarray(self.buf, len=length)
    Some(@utf8.decode_lossy(bytes.clamped_view()))
  }
}

///|
/// Write one UTF-8 protocol line to stdout (fd 1). `false` = host is gone.
pub fn shim_write_line(text : String) -> Bool {
  let payload = @utf8.encode(text)
  let newline : Bytes = b"\n"
  let ok = shim_ffi_write_all(1, payload, payload.length())
  let ok_nl = shim_ffi_write_all(1, newline, 1)
  ok >= 0 && ok_nl >= 0
}

///|
/// Write a diagnostics line to stderr (fd 2) — never part of the protocol.
pub fn shim_eprintln(text : String) -> Bool {
  let payload = @utf8.encode(text)
  let newline : Bytes = b"\n"
  let ok = shim_ffi_write_all(2, payload, payload.length())
  let ok_nl = shim_ffi_write_all(2, newline, 1)
  ok >= 0 && ok_nl >= 0
}
