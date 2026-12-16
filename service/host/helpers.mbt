// Small helpers shared by the host internals and tests: data-dir layout,
// ABI envelope accessors, session-event typing.

///|
/// Create the on-disk layout the service expects: sessions/, skills/.
pub async fn prepare_data_dir(data_dir : String) -> Unit {
  let _ = @fs.mkdir("\{data_dir}/sessions", recursive=true, allow_exist=true) catch {
    _ => ()
  }
  let _ = @fs.mkdir("\{data_dir}/skills", recursive=true, allow_exist=true) catch {
    _ => ()
  }
}

///|
/// ABI envelope `{ok, data|error}`: ok flag.
pub fn envelope_ok(envelope : Json) -> Bool {
  envelope is Object(fields) && fields.get("ok") is Some(True)
}

///|
/// ABI envelope: one string field of the `data` object.
pub fn envelope_field_string(envelope : Json, key : String) -> String? {
  match envelope {
    Object(fields) =>
      match fields.get("data") {
        Some(Object(data_fields)) =>
          match data_fields.get(key) {
            Some(String(text)) => Some(text)
            _ => None
          }
        _ => None
      }
    _ => None
  }
}

///|
/// ABI envelope: the `data` array's `id` fields (session listings).
pub fn envelope_array_ids(envelope : Json) -> Array[String] {
  match envelope {
    Object(fields) =>
      match fields.get("data") {
        Some(Array(items)) => {
          let ids : Array[String] = []
          for item in items {
            match item {
              Object(entry) =>
                match entry.get("id") {
                  Some(String(text)) => ids.push(text)
                  _ => ()
                }
              _ => ()
            }
          }
          ids
        }
        _ => []
      }
    _ => []
  }
}

///|
/// A session event's `type` (the wire keeps both `type` and legacy
/// `eventType`; the harness emits `type`).
pub fn event_type_of(event : Json) -> String? {
  match event {
    Object(fields) =>
      match fields.get("type") {
        Some(String(text)) => Some(text)
        _ =>
          match fields.get("eventType") {
            Some(String(text)) => Some(text)
            _ => None
          }
      }
    _ => None
  }
}
