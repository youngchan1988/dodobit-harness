// HarnessStream — websocket stream client for the harness service
// (sdk/CONTRACT.md §3), synchronous via drain-between-slices.

///|
pub struct HarnessStream {
  url : String
  frames : Array[Json]
  mut subscribers : Array[(Int, (Json) -> Unit)]
  mut subscriber_seq : Int
  mut closed : Bool
}

///|
pub fn HarnessStream::connect(url : String, timeout_ms~ : Int = 10000) -> HarnessStream raise @lib.HarnessError {
  ignore(timeout_ms)
  if js_ws_connect(url) == 0 {
    raise @lib.HarnessError::transport("websocket connect failed")
  }
  { url, frames: [], subscribers: [], subscriber_seq: 0, closed: false }
}

///|
pub fn HarnessStream::frames(self : HarnessStream) -> Array[Json] {
  self.frames
}

///|
pub fn HarnessStream::is_open(self : HarnessStream) -> Bool {
  !self.closed
}

///|
fn HarnessStream::drain(self : HarnessStream) -> Unit {
  let text = js_ws_drain()
  let value = @json.parse(text) catch { _ => return }
  match value {
    Array(items) =>
      // each drained element is a JSON-encoded frame string — parse it again
      for item in items {
        match item {
          String(frame_text) => {
            let frame = @json.parse(frame_text) catch { _ => continue }
            self.frames.push(frame)
            for entry in self.subscribers {
              let (_, subscriber) = entry
              subscriber(frame)
            }
          }
          _ => ()
        }
      }
    _ => ()
  }
}

///|
/// Subscribe to future frames; deliveries happen whenever the stream polls
/// (wait_for, ping, or any drain between sleep slices — there is no
/// background pump without async). Returns an unsubscribe function.
pub fn HarnessStream::on_frame(
  self : HarnessStream,
  subscriber : (Json) -> Unit,
) -> (() -> Unit) {
  self.drain()
  let id = self.subscriber_seq + 1
  self.subscriber_seq = id
  self.subscribers.push((id, subscriber))
  fn() -> Unit {
    let kept : Array[(Int, (Json) -> Unit)] = []
    for entry in self.subscribers {
      let (existing_id, existing_fn) = entry
      if existing_id != id {
        kept.push((existing_id, existing_fn))
      }
    }
    self.subscribers = kept
  }
}

///|
/// Resolve with the first frame (from `from_index`, default 0) matching the
/// predicate, scanning buffered frames first; raises on timeout or close.
pub fn HarnessStream::wait_for(
  self : HarnessStream,
  pred : (Json) -> Bool,
  timeout_ms : Int,
  from_index~ : Int = 0,
) -> Json raise @lib.HarnessError {
  let deadline = js_now() + timeout_ms.to_double()
  let mut seen = js_ws_write_count()
  while true {
    if self.closed {
      raise @lib.HarnessError::transport("websocket closed")
    }
    self.drain()
    for i in from_index..<self.frames.length() {
      if pred(self.frames[i]) {
        return self.frames[i]
      }
    }
    if js_now() >= deadline {
      raise @lib.HarnessError(@lib.HarnessFailure::{
        message: "waitFor timeout after \{timeout_ms}ms",
        status: None,
        code: None,
      })
    }
    let _ = js_ws_wait(seen, 30)
    seen = js_ws_write_count()
  }
  Json::null() // unreachable: every exit above returns or raises
}

///|
/// Send `{"type":"ping"}` and resolve on the next pong.
pub fn HarnessStream::ping(self : HarnessStream, timeout_ms~ : Int = 10000) -> Unit raise @lib.HarnessError {
  let from_index = self.frames.length()
  js_ws_send(Json::stringify(Json::object({ "type": Json::string("ping") })))
  let _ = self.wait_for(
    frame => frame_type(frame) == "pong",
    timeout_ms,
    from_index=from_index,
  )
}

///|
pub fn HarnessStream::close(self : HarnessStream) -> Unit {
  self.closed = true
  js_ws_close()
}

///|
/// Frame type discriminator ("hello", "session-event", …).
pub fn frame_type(frame : Json) -> String {
  match frame {
    Object(fields) =>
      match fields.get("type") {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
/// The `event.type` (or legacy `event.eventType`) of a session-event frame.
pub fn session_event_type(frame : Json) -> String {
  match frame {
    Object(fields) =>
      match fields.get("event") {
        Some(event) =>
          match event {
            Object(event_fields) =>
              match event_fields.get("type") {
                Some(String(text)) => text
                _ =>
                  match event_fields.get("eventType") {
                    Some(String(text)) => text
                    _ => ""
                  }
              }
            _ => ""
          }
        None => ""
      }
    _ => ""
  }
}

///|
/// The `sessionId` of a session-event frame ("" when absent — decision
/// requests carry an empty sessionId).
pub fn frame_session_id(frame : Json) -> String {
  match frame {
    Object(fields) =>
      match fields.get("sessionId") {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

