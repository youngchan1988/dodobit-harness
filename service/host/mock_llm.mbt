// The mock LLM dispatch, ported from dodobit-desktop harness-worker.mjs
// `mockLlm`: the deterministic model the whole E2E suite drives. A small
// command language turns "/run …", "/sh …" etc. into scripted tool calls; a
// message shaped like a tool result gets the "tool: …" step-2 reply; the
// compaction pass returns a fixed summary. Everything else echoes the last
// user text (with the compacted-echo prefix once a compaction summary is in
// the conversation). Returns the chunk-record JSON array string.

///|
const MOCK_CANCELLED_CHUNKS : String = "[{\"t\":\"finish\",\"i\":0,\"r\":\"error\",\"message\":\"cancelled by user\",\"code\":\"cancelled\"}]"

///|
fn tool_call_chunks(name : String, args : String) -> String {
  let records : Array[Json] = [
    Json::object({
      "t": Json::string("start"),
      "i": Json::number(0.0),
      "b": Json::string("tool_call"),
    }),
    Json::object({
      "t": Json::string("toolcall"),
      "i": Json::number(0.0),
      "id": Json::string("call1"),
      "name": Json::string(name),
      "args": Json::string(args),
    }),
    Json::object({
      "t": Json::string("end"),
      "i": Json::number(0.0),
      "block": Json::object({
        "type": Json::string("tool_call"),
        "id": Json::string("call1"),
        "name": Json::string(name),
        "arguments": Json::string(args),
      }),
    }),
    Json::object({
      "t": Json::string("usage"),
      "i": Json::number(1.0),
      "in": Json::number(3.0),
      "out": Json::number(5.0),
    }),
    Json::object({
      "t": Json::string("finish"),
      "i": Json::number(1.0),
      "r": Json::string("tool_calls"),
    }),
  ]
  Json::array(records).stringify()
}

///|
fn text_reply_chunks(text : String, usage_in : Int, usage_out : Int) -> String {
  let records : Array[Json] = [
    Json::object({
      "t": Json::string("start"),
      "i": Json::number(0.0),
      "b": Json::string("reasoning"),
    }),
    Json::object({
      "t": Json::string("reasoning"),
      "i": Json::number(0.0),
      "d": Json::string("解析请求并组织回答。"),
    }),
    Json::object({
      "t": Json::string("end"),
      "i": Json::number(0.0),
      "block": Json::object({
        "type": Json::string("reasoning"),
        "text": Json::string("解析请求并组织回答。"),
      }),
    }),
    Json::object({
      "t": Json::string("start"),
      "i": Json::number(1.0),
      "b": Json::string("text"),
    }),
    Json::object({
      "t": Json::string("text"),
      "i": Json::number(1.0),
      "d": Json::string(text),
    }),
    Json::object({
      "t": Json::string("end"),
      "i": Json::number(1.0),
      "block": Json::object({ "type": Json::string("text"), "text": Json::string(text) }),
    }),
    Json::object({
      "t": Json::string("usage"),
      "i": Json::number(1.0),
      "in": Json::number(usage_in.to_double()),
      "out": Json::number(usage_out.to_double()),
    }),
    Json::object({
      "t": Json::string("finish"),
      "i": Json::number(1.0),
      "r": Json::string("stop"),
    }),
  ]
  Json::array(records).stringify()
}

///|
fn json_obj(pairs : Array[(String, Json)]) -> Json {
  let fields : Map[String, Json] = Map::new()
  for pair in pairs {
    fields[pair.0] = pair.1
  }
  Json::object(fields)
}

///|
fn json_obj_string(pairs : Array[(String, String)]) -> String {
  json_obj(pairs.map(fn(pair) { (pair.0, Json::string(pair.1)) })).stringify()
}

///|
/// Message-content text blocks joined (mock's `(b.text ?? '').join('')`).
fn message_text(message : Json) -> String {
  match message {
    Object(fields) =>
      match fields.get("content") {
        Some(Array(blocks)) => {
          let parts : Array[String] = []
          for block in blocks {
            match block {
              Object(block_fields) =>
                match block_fields.get("text") {
                  Some(String(text)) => parts.push(text)
                  _ => ()
                }
              _ => ()
            }
          }
          parts.join("")
        }
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
fn last_of_role(messages : Json, role : String) -> Json? {
  match messages {
    Array(items) => {
      let mut found : Json? = None
      for message in items {
        match message {
          Object(fields) =>
            match fields.get("role") {
              Some(String(text)) =>
                if text == role {
                  found = Some(message)
                }
              _ => ()
            }
          _ => ()
        }
      }
      found
    }
    _ => None
  }
}

///|
/// The system prompt text (all system message contents joined with "---").
fn system_prompt_text(messages : Json) -> String {
  let parts : Array[String] = []
  match messages {
    Array(items) =>
      for message in items {
        match message {
          Object(fields) =>
            match fields.get("role") {
              Some(String("system")) => parts.push(message_text(message))
              _ => ()
            }
          _ => ()
        }
      }
    _ => ()
  }
  parts.join("\n---\n")
}

///|
fn conversation_compacted(messages : Json) -> Bool {
  match messages {
    Array(items) => {
      let mut found = false
      for message in items {
        if message_text(message).contains("<compacted-summary>") {
          found = true
        }
      }
      found
    }
    _ => false
  }
}

///|
fn parse_int_text(text : String) -> Int? {
  let trimmed = text.trim().to_string()
  if trimmed.is_empty() {
    return None
  }
  let mut value = 0
  for ch in trimmed {
    guard ch >= '0' && ch <= '9' else { return None }
    value = value * 10 + ch.to_int() - '0'.to_int()
  }
  Some(value)
}

///|
/// The mock dispatch. `cancelled` mirrors the JS SAB cancel check the mock
/// performed right before answering.
pub fn mock_llm_dispatch(request : String, cancelled : Bool) -> String {
  if cancelled {
    return MOCK_CANCELLED_CHUNKS
  }
  let parsed : Json = try {
    @json.parse(request)
  } catch {
    _ => Json::null()
  }
  let messages : Json = match parsed {
    Object(fields) => fields.get("messages").unwrap_or(Json::array([]))
    _ => Json::array([])
  }
  // Compaction pass: the harness asks for a structured summary.
  let purpose = match parsed {
    Object(fields) =>
      match fields.get("purpose") {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
  if purpose == "compaction" {
    return text_reply_chunks(
      "## Primary Request and Intent\n(milestone-3 e2e compaction summary of the earlier span)",
      10,
      20,
    )
  }
  let last_user_text = match last_of_role(messages, "user") {
    Some(message) => message_text(message)
    None => ""
  }
  // Step 2 of a scripted tool flow: the newest message is the tool result.
  match messages {
    Array(items) =>
      if items.length() > 0 {
        let last_message = items[items.length() - 1]
        let role = match last_message {
          Object(fields) =>
            match fields.get("role") {
              Some(String(text)) => text
              _ => ""
            }
          _ => ""
        }
        if role == "tool" {
          return text_reply_chunks("tool: \{message_text(last_message)}", 3, 5)
        }
      }
    _ => ()
  }
  // Scripted tool calls for the E2E decision/cancel flows.
  if last_user_text.has_prefix("/ask ") {
    let question = json_obj([
      ("id", Json::string("q1")),
      ("question", Json::string(last_user_text.substring(start=5))),
      (
        "options",
        Json::array([
          json_obj([("label", Json::string("选项A"))]),
          json_obj([("label", Json::string("选项B"))]),
        ]),
      ),
      ("multiSelect", Json::boolean(false)),
    ])
    return tool_call_chunks(
      "ask_user_question",
      json_obj([("questions", Json::array([question]))]).stringify(),
    )
  }
  if last_user_text.has_prefix("/ptc ") {
    return tool_call_chunks(
      "run_code",
      json_obj_string([
        ("description", "run ptc program"),
        ("code", last_user_text.substring(start=5)),
      ]),
    )
  }
  if last_user_text.has_prefix("/run ") {
    return tool_call_chunks(
      "host_echo",
      json_obj_string([("message", last_user_text.substring(start=5))]),
    )
  }
  if last_user_text.has_prefix("/subagent ") {
    return tool_call_chunks(
      "subagent",
      json_obj_string([
        ("description", "e2e delegation"),
        ("prompt", last_user_text.substring(start=10)),
      ]),
    )
  }
  if last_user_text.has_prefix("/skill ") {
    return tool_call_chunks(
      "skill",
      json_obj_string([
        ("name", last_user_text.substring(start=7).trim().to_string()),
      ]),
    )
  }
  if last_user_text.has_prefix("/jobout ") {
    return tool_call_chunks(
      "job_output",
      json_obj_string([
        ("job_id", last_user_text.substring(start=8).trim().to_string()),
      ]),
    )
  }
  if last_user_text.has_prefix("/jobkill ") {
    return tool_call_chunks(
      "job_kill",
      json_obj_string([
        ("job_id", last_user_text.substring(start=9).trim().to_string()),
        ("reason", "e2e kill"),
      ]),
    )
  }
  if last_user_text.has_prefix("/joblist") {
    return tool_call_chunks("job_list", "{}")
  }
  // Generic tool trigger: `/tool <name> {json args}`.
  if last_user_text.has_prefix("/tool ") {
    let rest = last_user_text.substring(start=6)
    let split = match rest.find(" ") {
      Some(index) => index
      None => -1
    }
    let name = if split > 0 {
      rest.substring(end=split)
    } else {
      rest
    }
    let raw_args = if split > 0 {
      rest.substring(start=split + 1)
    } else {
      "{}"
    }
    let args : String = try {
      @json.parse(raw_args).stringify()
    } catch {
      _ => "{}"
    }
    return tool_call_chunks(name, args)
  }
  // Prompt-section probe: report whether a marker reached the system prompt.
  if last_user_text.has_prefix("/prompt ") {
    let needle = last_user_text.substring(start=8).trim().to_string()
    let system = system_prompt_text(messages)
    let found = system.contains(needle)
    return text_reply_chunks("prompt: \{if found { "present" } else { "missing" }}", 2, 3)
  }
  if last_user_text.has_prefix("/shb ") {
    return tool_call_chunks(
      "bash",
      json_obj([
        ("description", Json::string("run background job")),
        ("run_in_background", Json::boolean(true)),
        ("command", Json::string(last_user_text.substring(start=5))),
      ]).stringify(),
    )
  }
  if last_user_text.has_prefix("/sh ") {
    return tool_call_chunks(
      "bash",
      json_obj([
        ("description", Json::string("run e2e command")),
        ("command", Json::string(last_user_text.substring(start=4))),
      ]).stringify(),
    )
  }
  if last_user_text.has_prefix("/sht ") {
    // timeoutMs variant: "/sht <ms> <command>"
    let rest = last_user_text.substring(start=5)
    let split = match rest.find(" ") {
      Some(index) => index
      None => -1
    }
    if split > 0 {
      let timeout = match parse_int_text(rest.substring(end=split)) {
        Some(value) => value.to_double()
        None => 0.0
      }
      return tool_call_chunks(
        "bash",
        json_obj([
          ("description", Json::string("run timed command")),
          ("timeoutMs", Json::number(timeout)),
          ("command", Json::string(rest.substring(start=split + 1))),
        ]).stringify(),
      )
    }
  }
  if last_user_text.has_prefix("/readat ") {
    // "/readat <path> <offset> [limit]"
    let parts : Array[String] = last_user_text
      .substring(start=8)
      .split(" ")
      .collect()
      .map(fn(view) { view.to_string() })
    let fields : Map[String, Json] = Map::new()
    fields["file_path"] = Json::string(parts.get(0).unwrap_or(""))
    fields["offset"] = Json::number(
      (parse_int_text(parts.get(1).unwrap_or("0")).unwrap_or(0)).to_double(),
    )
    match parts.get(2) {
      Some(limit) =>
        if limit != "" {
          match parse_int_text(limit) {
            Some(parsed) => fields["limit"] = Json::number(parsed.to_double())
            None => ()
          }
        }
      None => ()
    }
    return tool_call_chunks("read", Json::object(fields).stringify())
  }
  if last_user_text.has_prefix("/read ") {
    return tool_call_chunks(
      "read",
      json_obj_string([("file_path", last_user_text.substring(start=6))]),
    )
  }
  if last_user_text.has_prefix("/write ") {
    let rest = last_user_text.substring(start=7)
    let split = match rest.find(" :: ") {
      Some(index) => index
      None => -1
    }
    if split >= 0 {
      return tool_call_chunks(
        "write",
        json_obj_string([
          ("file_path", rest.substring(end=split)),
          ("content", rest.substring(start=split + 4)),
        ]),
      )
    }
  }
  if last_user_text.has_prefix("/edit ") {
    let parts : Array[String] = last_user_text
      .substring(start=6)
      .split(" :: ")
      .collect()
      .map(fn(view) { view.to_string() })
    return tool_call_chunks(
      "edit",
      json_obj_string([
        ("file_path", parts.get(0).unwrap_or("")),
        ("old_string", parts.get(1).unwrap_or("")),
        ("new_string", parts.get(2).unwrap_or("")),
      ]),
    )
  }
  if last_user_text.has_prefix("/editall ") {
    let parts : Array[String] = last_user_text
      .substring(start=9)
      .split(" :: ")
      .collect()
      .map(fn(view) { view.to_string() })
    let fields : Map[String, Json] = Map::new()
    fields["file_path"] = Json::string(parts.get(0).unwrap_or(""))
    fields["old_string"] = Json::string(parts.get(1).unwrap_or(""))
    fields["new_string"] = Json::string(parts.get(2).unwrap_or(""))
    fields["replace_all"] = Json::boolean(true)
    return tool_call_chunks("edit", Json::object(fields).stringify())
  }
  if last_user_text.has_prefix("/glob ") {
    return tool_call_chunks(
      "glob",
      json_obj_string([("pattern", last_user_text.substring(start=6))]),
    )
  }
  if last_user_text.has_prefix("/grep ") {
    return tool_call_chunks(
      "grep",
      json_obj_string([("pattern", last_user_text.substring(start=6))]),
    )
  }
  let prefix = if conversation_compacted(messages) {
    "compacted-echo"
  } else {
    "echo"
  }
  text_reply_chunks("\{prefix}: \{last_user_text}", 3, 5)
}
