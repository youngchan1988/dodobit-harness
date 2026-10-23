// Released v3 plugin-source conversion and declared message traversal.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/sources.ts` (106 lines).
//
// Deviations from the TS source, all deliberate:
// - TS returns the same event object when nothing changed, and its callers use
//   that identity (`toBe`) to skip rebuilding. A `SessionFormatEvent` has no
//   identity contract here, so the port compares the produced record with the
//   source record and returns the original event when they are equal. The
//   observable rule — "an untouched envelope keeps its payload" — is the same.
// - `SessionFormatJsonObject` is `Map[String, Json]`, a linked hash map, so a
//   rewritten record keeps the source's member order with `plugin` removed.
//   That is the order `Object.fromEntries` produces in the TS original.
// - `rewritePluginSource` / `rewriteV3MessageSource` are public: the specs
//   exercise them directly, and the v3 -> v4 stage is their only production
//   caller.

///|
/// The JSON object behind a value, or `None` for every other JSON shape.
fn json_object_or_none(value : Json) -> Map[String, Json]? {
  match value {
    Object(entries) => Some(entries)
    _ => None
  }
}

///|
/// The JSON string behind a value, or `None` for every other JSON shape.
fn json_string_or_none(value : Json) -> String? {
  match value {
    String(text) => Some(text)
    _ => None
  }
}

///|
/// The number behind a value, or `None` for every other JSON shape.
fn json_number_or_none(value : Json) -> Double? {
  match value {
    Number(number, ..) => Some(number)
    _ => None
  }
}

///|
/// A detached copy of one record with `key` set to `value`.
fn json_record_with(
  record : Map[String, Json],
  key : String,
  value : Json,
) -> Map[String, Json] {
  let copy = record.copy()
  copy[key] = value
  copy
}

///|
/// Visit only messages carried by first-party event payloads.
/// Source: `sources.ts:11` `mapEventMessages`.
///
/// `transform` receives the message record and returns either the same record
/// or a replacement; an unchanged record leaves the enclosing event alone.
/// TS's transform may throw, so the port's returns `Result` instead of raising:
/// the traversal itself is total, and only the caller's conversion can refuse.
pub fn map_event_messages(
  event : SessionFormatEvent,
  transform : (Map[String, Json]) -> Result[
    Map[String, Json],
    SessionFormatError,
  ],
) -> Result[SessionFormatEvent, SessionFormatError] {
  Ok(map_event_messages_raise(event, transform)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `map_event_messages`.
fn map_event_messages_raise(
  event : SessionFormatEvent,
  transform : (Map[String, Json]) -> Result[
    Map[String, Json],
    SessionFormatError,
  ],
) -> SessionFormatEvent raise SessionFormatError {
  let data = match json_object_or_none(event.data) {
    Some(data) => data
    None => return event
  }
  if event.type_ == "user/message" {
    let message = match transform(data) {
      Ok(message) => message
      Err(error) => raise error
    }
    return if message == data {
      event
    } else {
      { ..event, data: Json::object(message), }
    }
  }
  let carries_message = [
    "developer/message", "system/message", "assistant/message", "tool/result",
  ].contains(event.type_)
  if carries_message {
    let message = match
      json_object_or_none(data.get("message").unwrap_or(Json::null())) {
      Some(message) => message
      None => raise Invalid(event.type_ + " requires a message")
    }
    let mapped = match transform(message) {
      Ok(mapped) => mapped
      Err(error) => raise error
    }
    return if mapped == message {
      event
    } else {
      // The message member is replaced in place; every sibling is retained.
      {
        ..event,
        data: Json::object(
          json_record_with(data, "message", Json::object(mapped)),
        ),
      }
    }
  }
  let key = if event.type_ == "agent/inbox/spliced" {
    Some("inserted")
  } else if event.type_ == "session/title-llm-request" {
    Some("messages")
  } else {
    None
  }
  let key = match key {
    Some(key) => key
    None => return event
  }
  let messages = match data.get(key) {
    Some(Array(messages)) => messages
    _ => raise Invalid(event.type_ + " requires message array")
  }
  let mapped : Array[Json] = []
  let mut changed = false
  for value in messages {
    let message = match json_object_or_none(value) {
      Some(message) => message
      None => raise Invalid(event.type_ + " requires message objects")
    }
    let converted = match transform(message) {
      Ok(converted) => converted
      Err(error) => raise error
    }
    if converted != message {
      changed = true
      mapped.push(Json::object(converted))
    } else {
      mapped.push(value)
    }
  }
  if !changed {
    event
  } else {
    {
      ..event,
      data: Json::object(json_record_with(data, key, Json::array(mapped))),
    }
  }
}

///|
/// Released v3 plugin names whose current producer kind is not the plugin
/// string. Source: `sources.ts:44` `RENAMED_PRODUCERS`.
let renamed_producers : Map[String, String] = {
  "compact": "compact-checkpoint",
  "tools-code-mode": "ptc-mode",
  "tools-ptc": "ptc-mode",
  "dsh-compaction-basic": "compact-basic",
  "@deepseek-ai/dsh-system-prompt": "runtime-context",
}

///|
/// First-party v3 plugin identities that intentionally keep their current kind.
/// Source: `sources.ts:54` `RELEASED_SAME_NAME_PRODUCERS`.
let released_same_name_producers : Array[String] = [
  "agent-instructions", "session-reference", "team-message", "goal", "skill-invocation",
  "skill-catalog", "coordinator", "subagent-report", "subagent-settled", "webhook",
  "agent-message", "model-selection", "plan-mode", "time-context", "tmux-context",
  "user-approval", "repeat-tool-reminder", "tool-cordis", "cordis-host-runner", "tool-goal",
  "tool-jobs", "hooks-codex", "hooks-claude-code", "schedule", "dsh-session-title-llm",
]

///|
/// Resolve the current producer kind for one released v3 plugin string.
/// Source: `sources.ts:66` `producerKind`.
fn producer_kind(plugin : String, role : String?) -> String {
  if plugin == "@deepseek-ai/dsh-system-prompt" && role == Some("system") {
    return "system-prompt"
  }
  match renamed_producers.get(plugin) {
    Some(renamed) => renamed
    None =>
      if released_same_name_producers.contains(plugin) {
        plugin
      } else {
        "plugin:" + plugin
      }
  }
}

///|
/// Lift one released v3 plugin source into the current producer-owned shape.
/// Source: `sources.ts:78` `rewritePluginSource`.
///
/// A source with nothing but `kind` and `plugin` collapses to `{ kind }`; any
/// other member is retained with `plugin` dropped.
pub fn rewrite_plugin_source(
  source : Map[String, Json],
  seq : Int,
  role : String?,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(rewrite_plugin_source_raise(source, seq, role)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `rewrite_plugin_source`.
fn rewrite_plugin_source_raise(
  source : Map[String, Json],
  seq : Int,
  role : String?,
) -> Map[String, Json] raise SessionFormatError {
  let plugin = match source.get("plugin") {
    Some(String(plugin)) => plugin
    _ =>
      raise Invalid(
        "plugin source at seq " +
        seq.to_string() +
        " is not canonical: plugin requires a string",
      )
  }
  let kind = producer_kind(plugin, role)
  if source.length() == 2 {
    return { "kind": Json::string(kind) }
  }
  let converted : Map[String, Json] = Map([])
  for key, value in source {
    if key == "plugin" {
      continue
    }
    converted[key] = if key == "kind" { Json::string(kind) } else { value }
  }
  converted
}

///|
/// Convert released plugin wrappers while retaining every direct source kind
/// and its metadata. Source: `sources.ts:95` `rewriteV3MessageSource`.
pub fn rewrite_v3_message_source(
  source : Map[String, Json],
  seq : Int,
  role : String?,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(rewrite_v3_message_source_raise(source, seq, role)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `rewrite_v3_message_source`.
fn rewrite_v3_message_source_raise(
  source : Map[String, Json],
  seq : Int,
  role : String?,
) -> Map[String, Json] raise SessionFormatError {
  let kind = match source.get("kind") {
    Some(String(kind)) => kind
    _ => ""
  }
  if kind.length() == 0 {
    raise Invalid(
      "message source at seq " + seq.to_string() + " requires a nonempty kind",
    )
  }
  if kind == "plugin" {
    return rewrite_plugin_source_raise(source, seq, role)
  }
  source
}

///|
/// Rewrite one message's declared source, keeping every other member.
/// Source: the message transform `migration.ts:113` passes to
/// `mapEventMessages`.
pub fn rewrite_v3_message_sources(
  message : Map[String, Json],
  seq : Int,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(rewrite_v3_message_sources_raise(message, seq)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `rewrite_v3_message_sources`. A message without an
/// object source is returned untouched; native admission owns that refusal.
fn rewrite_v3_message_sources_raise(
  message : Map[String, Json],
  seq : Int,
) -> Map[String, Json] raise SessionFormatError {
  let source = match
    json_object_or_none(message.get("source").unwrap_or(Json::null())) {
    Some(source) => source
    None => return message
  }
  let role = json_string_or_none(message.get("role").unwrap_or(Json::null()))
  let converted = rewrite_v3_message_source_raise(source, seq, role)
  if converted == source {
    message
  } else {
    json_record_with(message, "source", Json::object(converted))
  }
}
