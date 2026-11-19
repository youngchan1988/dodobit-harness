// Opt-in request-preparation tmux-location context.
//
// Ported from deepseek-harness `packages/context/tmux-context/src/index.ts`
// (272 lines): the field vocabulary at `:62-83`, the state and reading
// renderers at `:175-186`, the refresh validation at `:195-204`, the
// projection at `:206-238`, and the prepended pre-step listener at
// `:240-271`.
//
// # Deviations from the TS source, all deliberate
//
// **The tmux query is a host seam.** TS ran one `tmux display-message`
// through the `ctx.shell` executor, comparing `#{pane_tty}` against this
// process's controlling terminal (`:120-168`); the shell executor is an
// unported companion service, so the port takes a `TmuxLocationSource`
// closure that answers the verified location (or `None` when this process
// is not genuinely inside a pane). The tty-match guard belongs to the
// host's implementation of that closure.
//
// **`Date.now()` is the module clock** shared with time-context.
//
// **The pre-step listener registers through the agent registry** — the
// port's uniform event-hosting deviation.

///|
/// The plugin's name, also its message-source tag.
/// Source: `index.ts:41`.
pub let tmux_context_name : String = "tmux-context"

///|
/// The projection key.
/// Source: `index.ts:225`.
pub let tmux_projection_key : String = "tmuxContext"

///|
/// Structured tmux location parsed from one reading.
/// Source: `:74-83` `TmuxLocation`.
pub(all) struct TmuxLocation {
  session_name : String
  window_index : String
  window_name : String
  pane_index : String
  pane_id : String
  window_active : String
  pane_active : String
  window_layout : String
} derive(Eq, @debug.Debug)

///|
/// The host's tmux location source: the verified location, or `None` when
/// this process is not genuinely running inside a tmux pane or the query
/// failed.
pub type TmuxLocationSource = () -> Result[TmuxLocation?, String] raise Error

///|
/// Render the stable tmux state block: the part compared for change
/// suppression.
/// Source: `:175-181` `renderState`.
pub fn render_state(location : TmuxLocation) -> String {
  "session " +
  location.session_name +
  ", window " +
  location.window_index +
  " \"" +
  location.window_name +
  "\", pane " +
  location.pane_index +
  " " +
  location.pane_id +
  "\nwindow active=" +
  location.window_active +
  ", pane active=" +
  location.pane_active +
  ", layout " +
  location.window_layout
}

///|
/// Render the full durable reading, including the volatile turn preamble.
/// Source: `:184-186` `renderReading`.
pub fn render_reading(location : TmuxLocation, turn : Int) -> String {
  "tmux location (turn " + turn.to_string() + "):\n" + render_state(location)
}

///|
/// Reject refresh intervals that cannot represent an exact
/// elapsed-millisecond threshold.
/// Source: `:195-204` `validateRefreshInterval`.
fn validate_refresh_interval(
  refresh_interval_ms : Int64?,
) -> Result[Unit, String] {
  match refresh_interval_ms {
    None => Ok(())
    Some(interval) =>
      if interval < 0L {
        Err(
          "tmux-context: refreshIntervalMs must be a non-negative safe integer, got " +
          interval.to_string(),
        )
      } else {
        Ok(())
      }
  }
}

///|
/// The folded tmux-context state: the stable state block and the time of
/// the latest injection, or `None` when the session has none.
/// Source: `:206-209` the zod schema.
pub(all) struct TmuxContextState {
  state : String
  time : Int64
} derive(Eq, @debug.Debug)

///|
/// Whether one user message carries this plugin's source tag.
fn is_tmux_injection(message : @llm.Message) -> Bool {
  match message.source {
    Named(name, _) => name == tmux_context_name
    _ => false
  }
}

///|
/// Register the tmux-context projection and the prepended pre-step
/// listener. The location source answers once per turn, for the first
/// request; re-injection happens only when the rendered state changed.
/// Source: `:220-272` `apply`.
pub fn[V] install_tmux_context(
  ctx : @cordis.Context[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
  agents~ : @agent.AgentRegistry[V],
  source~ : TmuxLocationSource,
  refresh_interval_ms? : Int64 = 0L,
) -> Result[() -> Unit, String] {
  match validate_refresh_interval(Some(refresh_interval_ms)) {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  let dispose_projection = projections.register(
    @session_projection.ProjectionDefinition::new(
      tmux_projection_key,
      fn(_state) { Ok(()) },
      fn(_header, _inherited) { Json::null() },
      fn(state, event) {
        match event.data {
          UserMessage(message) => {
            if !is_tmux_injection(message) {
              return state
            }
            // The stable state is the reading after its first newline.
            let text = match message.content[0] {
              Text(block) => block.text
              _ => return state
            }
            match find_char(text, '\n') {
              None => state
              Some(newline) =>
                Json::object({
                  "state": Json::string(text[newline + 1:].to_owned()),
                  "time": Json::number(event.time.to_double()),
                })
            }
          }
          _ => state
        }
      },
      state_version=1,
    ),
  ) catch {
    error => return Err(error.message())
  }
  let registry_state = projections
  let dispose_listener = agents.on_pre_step(
    fn(agent, payload, next) {
      let decision = next()
      let enter = match decision {
        Reject => return decision
        Enter(enter) => enter
      }
      if payload.signal.is_aborted() || payload.step != 1 {
        return decision
      }
      let raw_previous = registry_state.state_of(
        agent.session,
        tmux_projection_key,
      ) catch {
        _error => return decision
      }
      let previous : TmuxContextState? = match raw_previous {
        Some(Object(fields)) => {
          let state_text = match fields.get("state") {
            Some(String(state)) => state
            _ => return decision
          }
          let time = match fields.get("time") {
            Some(Number(time, ..)) => time.to_int64()
            _ => return decision
          }
          Some({ state: state_text, time, })
        }
        _ => None
      }
      if refresh_interval_ms > 0L {
        match previous {
          Some(previous) => {
            let now = now_ms()
            if now >= previous.time && now - previous.time < refresh_interval_ms {
              return decision
            }
          }
          None => ()
        }
      }
      // A failed query or absent pane injects nothing this turn: the
      // location is optional context, never a turn failure.
      let maybe_location : TmuxLocation? = try {
        match source() {
          Ok(location) => location
          Err(_reason) => None
        }
      } catch {
        _error => None
      }
      let location = match maybe_location {
        Some(location) => location
        None => return decision
      }
      let state = render_state(location)
      match previous {
        Some(previous) => if previous.state == state { return decision }
        None => ()
      }
      let text = render_reading(location, payload.turn)
      let injection = @llm.create_user_message(
        id=@llm.message_id("tmux-context-" + payload.turn.to_string()),
        content=[@llm.Text({ text, })],
        source=@llm.Named(
          tmux_context_name,
          Snapshot([{ name: tmux_context_name, text, }]),
        ),
      )
      Enter({ ..enter, messages: [injection, ..enter.messages], })
    },
    ctx,
    prepend=true,
  )
  Ok(fn() {
    let _ = dispose_listener()
    dispose_projection.dispose()
    ()
  })
}

///|
/// Find one ASCII character, by code unit.
fn find_char(raw : String, ch : Char) -> Int? {
  let units = raw.code_units()
  let wanted = ch.to_int()
  let mut index = 0
  while index < units.length() {
    if units[index].to_int() == wanted {
      return Some(index)
    }
    index = index + 1
  }
  None
}
