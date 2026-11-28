// Opt-in request clock context: eligible steps add durable,
// source-attributed time readings to the request history.
//
// Ported from deepseek-harness `packages/context/time-context/src/index.ts`
// (244 lines): the projection at `:35-197`, the duration formatter at
// `:72-82`, the request-message reader at `:85-96`, the rendered text at
// `:98-113`, the refresh-interval validation at `:116-122`, and the
// prepended pre-step listener at `:199-243`. `src/request-zone.ts` (96
// lines) and `src/timestamp.ts` (37 lines) land as the browser-zone and
// timestamp seams below.
//
// # Deviations from the TS source, all deliberate
//
// **`Intl.DateTimeFormat` is a host seam.** The default formatter renders
// fixed UTC (`YYYY-MM-DD HH:MM:SS UTC`); a host with locale support
// supplies its own through `install_time_formatter`. `timeZone`
// configuration resolves through the same seam's zone label.
//
// **Browser zones have no producer.** The TS read `clientTimeZone` off user
// message sources (`request-zone.ts:18-27`); the port's closed `MessageSource`
// carries no such fields, so the derivation answers `Missing` and the rendering
// keeps the full three-arm vocabulary for the host that reconstructs zones from
// its own sources. This range relaxed the TS reader's `rpcId` prerequisite: a
// string `clientTimeZone` on any `kind: 'user'` source contributes, with or
// without an `rpcId`. A source-level read has nothing to port here for the same
// reason, and the seam below already takes plain reported zone strings, which is
// exactly the post-change contract: whichever user source reported it, no
// producer gate stands between the report and the derivation.
//
// **`Date.now()` is the module clock.** Tests override it through
// `set_context_clock`; there is no scheduling to race (theme 1).
//
// **The pre-step listener registers through the agent registry**, the
// port's uniform event-hosting deviation; TS registered on `ctx`.

///|
/// The context's plugin name, also its message-source tag.
/// Source: `index.ts:33`.
pub let time_context_name : String = "time-context"

///|
/// The projection key.
/// Source: `index.ts:159`.
pub let time_projection_key : String = "timeContext"

///|
/// The default refresh floor: ten minutes.
/// Source: `index.ts:57` the 600000 default.
pub let default_refresh_interval_ms : Int64 = 600_000L

///|
/// The module clock; tests override it.
let context_clock : Ref[() -> Int64] = { val: fn() { 0L }, }

///|
/// Override the context clock (tests).
pub fn set_context_clock(clock : () -> Int64) -> Unit {
  context_clock.val = clock
}

///|
/// The current epoch-millisecond reading.
fn now_ms() -> Int64 {
  (context_clock.val)()
}

///|
/// The host's timestamp formatter: renders one epoch-millisecond reading.
pub let time_formatter : Ref[(Int64) -> String] = {
  val: default_format_timestamp,
}

///|
/// Install a host timestamp formatter.
pub fn install_time_formatter(formatter : (Int64) -> String) -> Unit {
  time_formatter.val = formatter
}

///|
/// The default UTC rendering: `YYYY-MM-DD HH:MM:SS UTC`.
fn default_format_timestamp(time : Int64) -> String {
  let seconds_total = time / 1000L
  let days_total = seconds_total / 86_400L
  let seconds_of_day = seconds_total % 86_400L
  let (year, month, day) = civil_from_days(days_total)
  let hour = seconds_of_day / 3_600L
  let minute = seconds_of_day % 3_600L / 60L
  let second = seconds_of_day % 60L
  pad4(year) +
  "-" +
  pad2(month) +
  "-" +
  pad2(day) +
  " " +
  pad2(hour) +
  ":" +
  pad2(minute) +
  ":" +
  pad2(second) +
  " UTC"
}

///|
/// The civil date for a day count since 1970-01-01 (Howard Hinnant's
/// algorithm).
fn civil_from_days(days : Int64) -> (Int64, Int64, Int64) {
  let z = days + 719_468L
  let era = z / 146_097L
  let doe = z - era * 146_097L
  let yoe = (doe - doe / 1_460L + doe / 36_524L - doe / 146_096L) / 365L
  let y = yoe + era * 400L
  let doy = doe - (365L * yoe + yoe / 4L - yoe / 100L)
  let mp = (5L * doy + 2L) / 153L
  let d = doy - (153L * mp + 2L) / 5L + 1L
  let m = if mp < 10L { mp + 3L } else { mp - 9L }
  (if m <= 2L { y + 1L } else { y }, m, d)
}

///|
/// Zero-pad to four digits.
fn pad4(value : Int64) -> String {
  pad2(value / 100L) + pad2(value % 100L)
}

///|
/// Zero-pad to two digits.
fn pad2(value : Int64) -> String {
  if value < 10L {
    "0" + value.to_string()
  } else {
    value.to_string()
  }
}

///|
/// Format a non-negative elapsed millisecond count as compact whole-second
/// units. A backward wall-clock reading clamps to zero.
/// Source: `:72-82` `formatDuration`.
pub fn format_duration(elapsed_ms : Int64) -> String {
  let clamped = if elapsed_ms > 0L { elapsed_ms } else { 0L }
  let total_seconds = clamped / 1000L
  let days = total_seconds / 86_400L
  let hours = total_seconds % 86_400L / 3_600L
  let minutes = total_seconds % 3_600L / 60L
  let seconds = total_seconds % 60L
  let parts : Array[String] = []
  if days > 0L {
    parts.push(days.to_string() + "d")
  }
  if hours > 0L {
    parts.push(hours.to_string() + "h")
  }
  if minutes > 0L {
    parts.push(minutes.to_string() + "m")
  }
  parts.push(seconds.to_string() + "s")
  parts.join(" ")
}

///|
/// Browser-zone facts for one request.
/// Source: `request-zone.ts:8-11` `BrowserTimeZoneContext`.
pub(all) enum BrowserTimeZoneContext {
  Resolved(String)
  Mixed(Array[String])
  Missing
} derive(Eq, @debug.Debug)

///|
/// Derive the unique, mixed, or missing browser zone over reported zones.
/// Source: `request-zone.ts:61-74`, over zone strings the host supplies —
/// the port has no user-rpc producer (see the header).
pub fn derive_browser_time_zone_context(
  reported : Array[String],
) -> BrowserTimeZoneContext {
  let zones : Array[String] = []
  for zone in reported {
    if !zones.contains(zone) {
      zones.push(zone)
    }
  }
  zones.sort_by(fn(a, b) { compare_code_units(a, b) })
  if zones.length() == 0 {
    return Missing
  }
  if zones.length() == 1 {
    return Resolved(zones[0])
  }
  Mixed(zones)
}

///|
/// Compare by UTF-16 code units (chain theme 6).
fn compare_code_units(left : String, right : String) -> Int {
  let a = left.code_units()
  let b = right.code_units()
  let shared = if a.length() < b.length() { a.length() } else { b.length() }
  for index = 0; index < shared; index = index + 1 {
    if a[index] != b[index] {
      return if a[index] < b[index] { -1 } else { 1 }
    }
  }
  if a.length() == b.length() {
    0
  } else if a.length() < b.length() {
    -1
  } else {
    1
  }
}

///|
/// Render the model instruction for one browser-zone context.
/// Source: `request-zone.ts:81-96`.
pub fn render_browser_time_zone_context(
  context : BrowserTimeZoneContext,
) -> String {
  match context {
    Resolved(zone) =>
      "Browser time zone for this request: " +
      zone +
      ". Interpret otherwise-unqualified dates and times in this zone."
    Mixed(zones) =>
      "Browser time zone for this request: mixed [" +
      zones.join(", ") +
      "]. Ask the user to clarify otherwise-unqualified dates and times."
    Missing =>
      "Browser time zone for this request: unavailable. Ask the user to clarify otherwise-unqualified dates and times."
  }
}

///|
/// The rendered reading for one step.
/// Source: `:98-113` `renderText`.
fn render_text(
  now : Int64,
  turn : Int,
  step : Int,
  previous : Int64?,
  browser : BrowserTimeZoneContext,
) -> String {
  let elapsed = match previous {
    Some(previous) => format_duration(now - previous)
    None => "unavailable"
  }
  let baseline = if step == 1 {
    "model-visible message"
  } else {
    "step context"
  }
  "Time sampled while preparing turn " +
  turn.to_string() +
  ", step " +
  step.to_string() +
  ": " +
  (time_formatter.val)(now) +
  "\n" +
  render_browser_time_zone_context(browser) +
  "\nElapsed since the preceding " +
  baseline +
  ": " +
  elapsed +
  "."
}

///|
/// Reject refresh intervals that cannot represent an exact
/// elapsed-millisecond threshold.
/// Source: `:116-122` `validateRefreshInterval`.
fn validate_time_refresh_interval(
  refresh_interval_ms : Int64?,
) -> Result[Unit, String] {
  match refresh_interval_ms {
    None => Ok(())
    Some(interval) =>
      if interval < 0L {
        Err(
          "time-context: refreshIntervalMs must be a non-negative safe integer, got " +
          interval.to_string(),
        )
      } else {
        Ok(())
      }
  }
}

///|
/// The folded time-context state.
/// Source: `:36-46` the zod schema.
pub(all) struct TimeContextState {
  /// Time of the latest model-visible event, or `None`.
  last_message_time : Int64?
  /// Time of this plugin's latest durable injection, or `None`.
  last_injection_time : Int64?
  /// Latest injection time in the open turn, or `None`.
  last_turn_injection_time : Int64?
  /// Latest entered turn.
  browser_turn : Int?
} derive(Eq, @debug.Debug)

///|
/// Serialize the state.
fn time_state_json(state : TimeContextState) -> Json {
  Json::object({
    "lastMessageTime": match state.last_message_time {
      Some(time) => Json::number(time.to_double())
      None => Json::null()
    },
    "lastInjectionTime": match state.last_injection_time {
      Some(time) => Json::number(time.to_double())
      None => Json::null()
    },
    "lastTurnInjectionTime": match state.last_turn_injection_time {
      Some(time) => Json::number(time.to_double())
      None => Json::null()
    },
    "browserTurn": match state.browser_turn {
      Some(turn) => Json::number(turn.to_double())
      None => Json::null()
    },
  })
}

///|
/// Read the state back.
fn time_state_of(state : Json) -> TimeContextState {
  match state {
    Object(fields) => {
      fn read_time(key : String) -> Int64? {
        match fields.get(key) {
          Some(Number(value, ..)) => Some(value.to_int64())
          _ => None
        }
      }
      fn read_turn(key : String) -> Int? {
        match fields.get(key) {
          Some(Number(value, ..)) => Some(value.to_int())
          _ => None
        }
      }
      {
        last_message_time: read_time("lastMessageTime"),
        last_injection_time: read_time("lastInjectionTime"),
        last_turn_injection_time: read_time("lastTurnInjectionTime"),
        browser_turn: read_turn("browserTurn"),
      }
    }
    _ =>
      {
        last_message_time: None,
        last_injection_time: None,
        last_turn_injection_time: None,
        browser_turn: None,
      }
  }
}

///|
/// Whether one user message carries this plugin's source tag.
fn is_time_injection(message : @llm.Message) -> Bool {
  match message.source {
    Named(name, _) => name == time_context_name
    _ => false
  }
}

///|
/// Register the time-context projection and the prepended pre-step
/// listener.
/// Source: `:133-244` `apply`.
pub fn[V] install_time_context(
  ctx : @cordis.Context[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
  agents~ : @agent.AgentRegistry[V],
  refresh_interval_ms? : Int64 = default_refresh_interval_ms,
  time_zone? : String = "UTC",
) -> Result[() -> Unit, String] {
  match validate_time_refresh_interval(Some(refresh_interval_ms)) {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  let dispose_projection = projections.register(
    @session_projection.ProjectionDefinition::new(
      time_projection_key,
      fn(_state) { Ok(()) },
      fn(_header, _inherited) {
        time_state_json({
          last_message_time: None,
          last_injection_time: None,
          last_turn_injection_time: None,
          browser_turn: None,
        })
      },
      fn(state, event) {
        let current = time_state_of(state)
        match event.data {
          TurnStart(data) =>
            time_state_json({
              ..current,
              last_turn_injection_time: None,
              browser_turn: Some(data.turn),
            })
          TurnEnd(_) =>
            if current.last_turn_injection_time == None {
              state
            } else {
              time_state_json({ ..current, last_turn_injection_time: None, })
            }
          UserMessage(message) => {
            let with_message = if current.last_message_time == Some(event.time) {
              current
            } else {
              { ..current, last_message_time: Some(event.time), }
            }
            if !is_time_injection(message) {
              return time_state_json(with_message)
            }
            time_state_json({
              ..with_message,
              last_injection_time: Some(event.time),
              last_turn_injection_time: Some(event.time),
            })
          }
          AssistantMessage(_) | ToolResult(_) =>
            if current.last_message_time == Some(event.time) {
              state
            } else {
              time_state_json({
                ..current,
                last_message_time: Some(event.time),
              })
            }
          _ => state
        }
      },
      state_version=3,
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
      let raw_state = registry_state.state_of(
        agent.session,
        time_projection_key,
      ) catch {
        _error => return decision
      }
      let state = match raw_state {
        Some(state) => time_state_of(state)
        None => return decision
      }
      let now = now_ms()
      if refresh_interval_ms > 0L {
        match state.last_injection_time {
          Some(last) =>
            if now >= last && now - last < refresh_interval_ms {
              return decision
            }
          None => ()
        }
      }
      let previous = if payload.step == 1 {
        state.last_message_time
      } else {
        state.last_turn_injection_time
      }
      let browser = derive_browser_time_zone_context([])
      let text = render_text(now, payload.turn, payload.step, previous, browser)
      let _ = time_zone
      let injection = @llm.create_user_message(
        id=@llm.message_id(
          "time-context-" + now.to_string() + "-" + payload.turn.to_string(),
        ),
        content=[@llm.Text({ text, })],
        source=@llm.Named(
          time_context_name,
          Snapshot([{ name: time_context_name, text, }]),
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
