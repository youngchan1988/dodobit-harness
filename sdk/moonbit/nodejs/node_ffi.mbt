// extern "js" bindings over glue.cjs (loaded via NODE_OPTIONS --require).
// All transport is synchronous: HTTP parks in Atomics.wait inside the bridge,
// websocket frames arrive between the short sleep slices wait_for takes.

///|
extern "js" fn js_http_request(method : String, url : String, body_base64 : String) -> String =
  "(m, u, b) => globalThis.__mbHttpRequest(m, u, b)"

///|
extern "js" fn js_ws_connect(url : String) -> Int =
  "(u) => globalThis.__mbWsConnect(u)"

///|
extern "js" fn js_ws_send(text : String) -> Unit =
  "(t) => globalThis.__mbWsSend(t)"

///|
extern "js" fn js_ws_drain() -> String =
  "() => globalThis.__mbWsDrain()"

///|
extern "js" fn js_ws_write_count() -> Int =
  "() => globalThis.__mbWsWriteCount()"

///|
extern "js" fn js_ws_wait(expected : Int, ms : Int) -> Int =
  "(e, ms) => globalThis.__mbWsWait(e, ms)"

///|
extern "js" fn js_wait_slice(ms : Int) -> Unit =
  "(ms) => globalThis.__mbWsWaitSlice(ms)"

///|
extern "js" fn js_ws_close() -> Unit =
  "() => globalThis.__mbWsClose()"

///|
extern "js" fn js_now() -> Double =
  "() => Date.now()"

///|
extern "js" fn js_exit(code : Int) -> Unit =
  "(code) => process.exit(code)"

///|
extern "js" fn js_env(key : String) -> String? =
  "(k) => process.env[k] !== undefined ? process.env[k] : undefined"

extern "js" fn js_turn_start(id : Int, base : String, session_id : String, text_base64 : String) -> Int =
  "(id, b, s, t) => globalThis.__mbTurnStart(id, b, s, t)"

///|
extern "js" fn js_turn_ready(id : Int) -> Int =
  "(id) => globalThis.__mbTurnReady(id)"

///|
extern "js" fn js_turn_wait(ms : Int) -> Int =
  "(ms) => globalThis.__mbTurnWait(ms)"

///|
extern "js" fn js_turn_result(id : Int) -> String =
  "(id) => globalThis.__mbTurnResult(id)"

///|
extern "js" fn js_encode_b64(text : String) -> String =
  "(t) => Buffer.from(t, 'utf8').toString('base64')"

///|
let turn_seq : Ref[Int] = Ref::new(0)

///|
/// Start a turn in the pre-booted background worker and return its handle
/// (the MoonBit equivalent of the TS floating `client.sendMessage(...)`).
pub fn turn_start(
  base : String,
  session_id : String,
  text : String,
) -> Int {
  turn_seq.val = turn_seq.val + 1
  let id = turn_seq.val
  let _ = js_turn_start(id, base, session_id, js_encode_b64(text))
  id
}

///|
/// Join a background turn: parks on the SAB ready flag (waking early when the
/// worker notifies) and walks the standard envelope on the reply.
pub fn turn_join(
  handle : Int,
  timeout_ms~ : Int = 120000,
) -> Json raise @lib.HarnessError {
  let deadline = js_now() + timeout_ms.to_double()
  while js_turn_ready(handle) == 0 {
    if js_now() >= deadline {
      raise @lib.HarnessError(@lib.HarnessFailure::{
        message: "turn join timeout after \{timeout_ms}ms",
        status: None,
        code: None,
      })
    }
    let _ = js_turn_wait(20)
  }
  let reply_text = js_turn_result(handle)
  let value = @json.parse(reply_text) catch {
    _ => raise @lib.HarnessError::transport("bridge returned an unparsable turn reply")
  }
  match value {
    Object(fields) => {
      let status = match fields.get("status") {
        Some(Number(n, ..)) => n.to_int()
        _ => 0
      }
      if status == 0 {
        let error = match fields.get("error") {
          Some(String(text)) => text
          _ => "bridge transport failure"
        }
        raise @lib.HarnessError::transport(error)
      }
      let body = match fields.get("base64") {
        Some(String(encoded)) =>
          @base64.decode(encoded) catch {
            _ => raise @lib.HarnessError::transport("bridge turn body was not valid base64")
          }
        _ => b""
      }
      @lib.parse_envelope({ status, body })
    }
    _ => raise @lib.HarnessError::transport("bridge returned an unparsable turn reply")
  }
}


///|
/// Park the thread for `ms` milliseconds (conformance settle delays).
pub fn sleep_slice(ms : Int) -> Unit {
  js_wait_slice(ms)
}
