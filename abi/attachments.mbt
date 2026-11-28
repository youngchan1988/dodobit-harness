// Multi-part message entry: attachments ride the durable Image/File content
// blocks the llm package already models. The host uploads bytes first and
// resolves its receipt ids into attachment refs; this export only admits the
// resolved parts into the durable log (the session format already accepts
// image/file blocks).

///|
/// Send one user message composed of multiple parts. `parts` is a JSON array
/// of content blocks in the wire form — `{type:"text",text}`,
/// `{type:"image",attachment:{...}}`, `{type:"file",attachment:{...}}`. Only
/// these three kinds are admitted here; anything else (or an unparseable
/// ref) fails the call without touching the session.
pub fn abi_send_message_parts(session_id : String, parts : String) -> String {
  try {
    let state = require_state()
    let agent = require_agent(state, session_id)
    let parsed = @json.parse(parts)
    let raw : Array[Json] = match parsed {
      Array(items) => items
      _ => fail("parts must be a JSON array")
    }
    if raw.length() == 0 {
      fail("parts must not be empty")
    }
    let blocks : Array[@llm.ContentBlock] = []
    for item in raw {
      match @llm.content_block_from_json(item) {
        Some(@llm.Text(payload)) => blocks.push(@llm.Text(payload))
        Some(@llm.Image(block)) => blocks.push(@llm.Image(block))
        Some(@llm.File(block)) => blocks.push(@llm.File(block))
        _ => fail("parts admit only text, image, and file blocks")
      }
    }
    let message = @llm.create_user_message(
      id=@llm.message_id(host_next_message_id()),
      content=blocks,
      source=@llm.User,
    )
    // Same user-skill pre-step as the plain-text entry, keyed on the first
    // text part.
    let mut first_text = ""
    for block in blocks {
      match block {
        @llm.Text(payload) => if first_text == "" { first_text = payload.text }
        _ => ()
      }
    }
    if first_text != "" {
      skill_ui_inject_pre_step(state, agent, session_id, first_text)
    }
    state.agents.with_initiator(agent, fn() { (agent.driver().followup)(message) })
    // Title: the first text part, mirroring the plain-text entry.
    let mut title_text = ""
    for block in blocks {
      match block {
        @llm.Text(payload) => if title_text == "" { title_text = payload.text }
        _ => ()
      }
    }
    if title_text != "" {
      match state.metas.get(session_id) {
        Some(meta) =>
          match field(meta, "title") {
            Some(String(existing)) =>
              if existing == "" {
                state.metas[session_id] = with_title(meta, title_text)
              }
            _ => ()
          }
        None => ()
      }
    }
    ok_json(Json::object({ "status": Json::string(agent.status().label()) }))
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}
