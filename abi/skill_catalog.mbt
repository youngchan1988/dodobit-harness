// Skill catalog for the desktop UI: the user-invocable `/name` directory
// (abi_list_skills) and the abi_send_message pre-step that injects a `/name`
// skill's rendered body as developer instructions on the turn's first step
// boundary. Ported from the dsh host's skill pre-step ("recognize a leading
// `/name`, inject the rendered skill body") with the same plain-text decision:
// the `/name` text stays verbatim in the user message, and
// disable-model-invocation skills stay user-invocable through this path.

///|
/// Tolerant session cwd for cwd-sensitive skill lookups: an unknown or
/// tombstoned session yields None (the provider falls back to its defaults).
fn skill_ui_session_cwd(state : HostState, session_id : String) -> String? {
  if state.deleted.get(session_id).unwrap_or(false) {
    return None
  }
  match state.agents.get(@session.session_id(session_id)) {
    Some(agent) => agent.session().header.cwd
    None => None
  }
}

///|
/// The user-invocable skill catalog for the composer `/` directory: one wire
/// entry per skill, name-sorted by the registry.
pub fn abi_list_skills(session_id : String) -> String {
  try {
    let state = require_state()
    let lookup : @skill.SkillLookup = { cwd: skill_ui_session_cwd(state, session_id) }
    let items : Array[Json] = []
    for summary in state.skills.list(lookup) {
      if !summary.invocation.user_invocable {
        continue
      }
      let fields : Map[String, Json] = Map::new()
      fields["name"] = Json::string(summary.name)
      fields["description"] = Json::string(summary.description)
      match summary.when_to_use {
        Some(when) => fields["whenToUse"] = Json::string(when)
        None => ()
      }
      fields["modelInvocable"] = Json::boolean(summary.invocation.model_invocable)
      match summary.path {
        Some(path) => fields["path"] = Json::string(path)
        None => ()
      }
      items.push(Json::object(fields))
    }
    ok_json(Json::array(items))
  } catch {
    // A provider's malformed catalog fails as a coded SkillError; its
    // message is the useful text (the type has no Show impl).
    error =>
      error_json(
        match @skill.skill_error_info(error) {
          Some((message, _)) => message
          None => @llm.error_chain(error)
        },
      )
  }
}

///|
/// Parse one leading `/name` skill invocation: the first token after the
/// slash, validated against the skill-name grammar. None when the text does
/// not open with a plausible skill reference.
fn skill_ui_invoked_name(text : String) -> String? {
  if !text.has_prefix("/") {
    return None
  }
  let buf = StringBuilder::new()
  let mut started = false
  for ch in text {
    if !started {
      // Skip the leading '/' itself.
      started = true
      continue
    }
    if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
      break
    }
    buf.write_char(ch)
  }
  let name = buf.to_string()
  if name.length() == 0 {
    return None
  }
  if @skill.is_skill_name(name) {
    Some(name)
  } else {
    None
  }
}

///|
/// The abi_send_message pre-step: when the text opens with `/name` and the
/// registry holds that skill, queue its rendered body as a developer
/// instructions message on the next step boundary. The queued turn's first
/// step claims the injection ahead of the user message, so the model reads
/// the skill body with the user's `/name …` prompt.
fn skill_ui_inject_pre_step(
  state : HostState,
  agent : @agent.Agent[HostService],
  session_id : String,
  text : String,
) -> Unit raise {
  let name = match skill_ui_invoked_name(text) {
    Some(name) => name
    None => return
  }
  let lookup : @skill.SkillLookup = { cwd: skill_ui_session_cwd(state, session_id) }
  let definition = match state.skills.get(name, lookup) {
    Some(definition) => definition
    None => return
  }
  let rendered = @skill.render_skill_content(
    name,
    definition.summary.provider,
    definition.summary.resource_base,
    definition.content,
  )
  let message = @llm.create_developer_message(
    id=@llm.message_id(host_next_message_id()),
    content=[@llm.Text({ text: rendered })],
    source=@llm.Named("skill-invocation", Instructions),
  )
  (agent.driver().inject)(message)
}
