// Shared builders and assertions for the `session_projection` blackbox suite.
//
// The cases themselves live in `projection_test.mbt`, each named with the
// `deepseek-harness` `registry.spec.ts` line it comes from. This file holds the
// shapes those cases construct: the four spec units, their hand-written
// validators (the port of the spec's `zod` schemas), the session fixtures, and
// the mount.
//
// The spec's `declare module` augmentations (`registry.spec.ts:24-42`) have no
// port — see `types.mbt` — but its four declared keys survive as this package's
// units, one for one:
//   * `test/marks` — whole-value, last `test/mark` wins, nullable state.
//   * `test/count` — host-only, counts every event.
//   * `test/stable-view` — client-visible state with a view that reuses its
//     reference, the case the publication gates are about.
//   * `test/cut` — host-only, its `init` echoes the inherited prefix length.

///|
/// One JSON number.
fn jnum(value : Double) -> Json {
  Json::number(value)
}

///|
/// One JSON array of strings.
fn jstrings(values : Array[String]) -> Json {
  let items : Array[Json] = []
  for value in values {
    items.push(Json::string(value))
  }
  Json::array(items)
}

///|
/// The `{ marks: [...] }` shape both the state and the wire use.
fn marks(values : Array[String]) -> Json {
  Json::object(Map([("marks", jstrings(values))]))
}

///|
/// The object at `value`, or an abort naming the shape the caller expected.
fn as_object(value : Json, what : String) -> Map[String, Json] {
  match value {
    Json::Object(entries) => entries
    _ => abort("\{what} must be a JSON object")
  }
}

///|
/// One field of a JSON object, or an abort.
fn field(value : Json, name : String, what : String) -> Json {
  match as_object(value, what).get(name) {
    Some(field) => field
    None => abort("\{what} lacks the field \{name}")
  }
}

///|
/// One JSON number as an Int, or an abort.
fn as_int(value : Json, what : String) -> Int {
  match value {
    Json::Number(number, ..) => number.to_int()
    _ => abort("\{what} must be a JSON number")
  }
}

///|
/// Accept the `{ marks: string[] }` shape — the spec's `marksViewSchema`
/// (`registry.spec.ts:52`).
fn marks_schema(value : Json) -> Result[Unit, String] {
  let entries = match value {
    Json::Object(entries) => entries
    _ => return Err("must be an object")
  }
  match entries.get("marks") {
    Some(Json::Array(items)) => {
      for item in items {
        match item {
          Json::String(_) => ()
          _ => return Err("marks must be an array of strings")
        }
      }
      Ok(())
    }
    _ => Err("marks must be an array")
  }
}

///|
/// The nullable half: `marksViewSchema.nullable()`, the state schema of
/// `test/marks` (`registry.spec.ts:64`).
fn marks_state_schema(value : Json) -> Result[Unit, String] {
  match value {
    Null => Ok(())
    _ => marks_schema(value)
  }
}

///|
/// Accept a non-negative integer — `z.number().int().nonnegative()`
/// (`registry.spec.ts:76`).
fn nonnegative_int_schema(value : Json) -> Result[Unit, String] {
  match value {
    Json::Number(number, ..) =>
      if number >= 0.0 && number == number.to_int().to_double() {
        Ok(())
      } else {
        Err("must be a non-negative integer")
      }
    _ => Err("must be a number")
  }
}

///|
/// The `test/stable-view` state schema (`registry.spec.ts:85-89`).
fn stable_view_schema(value : Json) -> Result[Unit, String] {
  let _ = match value {
    Json::Object(_) => ()
    _ => return Err("must be an object")
  }
  match
    nonnegative_int_schema(field(value, "revision", "a stable-view state")) {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  marks_schema(field(value, "value", "a stable-view state"))
}

///|
/// One `time` for a hand-built event.
fn event_time(value : Int) -> Int64 {
  value.to_int64()
}

///|
/// A hand-built session event carrying a payload of the named type.
/// The spec's inline `{ type, seq, time, data }` literals
/// (`registry.spec.ts:170-171`, `:594-597`, `:744-747`).
fn raw_event(
  type_name : String,
  seq : Int,
  data : Json,
) -> @session.SessionEvent {
  {
    seq: seq_number(seq),
    time: event_time(seq),
    data: @session.Extension(type_name, data),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
/// A hand-built `turn/start`.
fn turn_start_event(seq : Int, turn : Int) -> @session.SessionEvent {
  {
    seq: seq_number(seq),
    time: event_time(seq),
    data: @session.TurnStart({ turn, }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
/// A hand-built `turn/end`.
fn turn_end_event(seq : Int, turn : Int) -> @session.SessionEvent {
  {
    seq: seq_number(seq),
    time: event_time(seq),
    data: @session.TurnEnd({ turn, reason: @session.Completed, }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
/// One session id.
fn sid(value : String) -> @session.SessionId {
  @session.session_id(value)
}

///|
/// One log offset the caller has already bounded.
fn off(value : Int) -> @session.SessionLogOffset {
  match @session.session_log_offset(value) {
    Ok(offset) => offset
    Err(_) => abort("a test offset is negative: \{value}")
  }
}

///|
/// One sequence number the caller has already bounded.
fn seq_number(value : Int) -> @session.SessionSeq {
  match @session.session_seq(value) {
    Ok(seq) => seq
    Err(_) => abort("a test sequence number is negative: \{value}")
  }
}

///|
/// The cursor standing for `value`, or the empty-log cursor for `-1` — the
/// spec's numeric `SessionSeqCursor` (`registry.spec.ts:210`).
fn cursor(value : Int) -> @session.SessionSeqCursor {
  if value < 0 {
    @session.BeforeFirst
  } else {
    @session.At(seq_number(value))
  }
}

///|
/// The immutable header `restore` uses in every spec case
/// (`registry.spec.ts:53-58`).
fn restore_header() -> @session.SessionHeader {
  {
    version: @session.SESSION_FORMAT_VERSION,
    id: sid("projection-restore"),
    created_at: 0L,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
}

///|
/// One checkpoint row from a spec's inline literal.
fn row(
  ver : Int,
  seq : Int,
  val : Json,
) -> @session_projection.ProjectionCheckpointRow {
  @session_projection.ProjectionCheckpointRow::new(ver, cursor(seq), val)
}

///|
/// One checkpoint from inline rows.
fn checkpoint(
  entries : Array[(String, @session_projection.ProjectionCheckpointRow)],
) -> @session_projection.ProjectionCheckpoint {
  Map(entries)
}

///|
/// Append one `test/mark`, the spec's `mark` helper (`registry.spec.ts:119-120`).
fn mark(
  session : @session.Session,
  values : Array[String],
) -> @session.SessionEvent raise @session.SessionError {
  session.append(@session.Extension("test/mark", marks(values)))
}

///|
/// Append one `turn/start`.
fn append_turn_start(
  session : @session.Session,
  turn : Int,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(@session.TurnStart({ turn, }))
}

///|
/// The `marks[0]` token of a `test/mark` event, or `None` for any other event
/// — the spec's `event.data.marks[0]` (`registry.spec.ts:314`).
fn mark_token(event : @session.SessionEvent) -> String? {
  let payload = match event.data {
    @session.Extension(name, payload) =>
      if name == "test/mark" {
        Some(payload)
      } else {
        None
      }
    _ => None
  }
  match payload {
    None => None
    Some(payload) =>
      match field(payload, "marks", "a test/mark payload") {
        Json::Array(items) =>
          if items.length() == 0 {
            None
          } else {
            match items[0] {
              Json::String(token) => Some(token)
              _ => None
            }
          }
        _ => None
      }
  }
}

///|
/// The `revision` field of a `test/stable-view` state.
fn revision_of(state : Json) -> Int {
  as_int(
    field(state, "revision", "a stable-view state"),
    "a stable-view revision",
  )
}

///|
/// The `value` field of a `test/stable-view` state.
fn stable_value_of(state : Json) -> Json {
  field(state, "value", "a stable-view state")
}

///|
/// Whole-value unit: latest `test/mark` event wins; unrelated events return the
/// same state reference — the spec's `marksUnit` (`registry.spec.ts:60-71`).
///
/// The TS `key`/`stateSchema`/`init`/`apply`/`wire` fields land on the port's
/// `ProjectionDefinition` field for field; only the state carrier differs (see
/// `types.mbt`).
fn marks_unit() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "test/marks",
    marks_state_schema,
    fn(_header, _inherited) { Json::null() },
    fn(state, event) {
      match event.data {
        @session.Extension(name, payload) =>
          if name == "test/mark" {
            payload
          } else {
            state
          }
        _ => state
      }
    },
    wire=@session_projection.ProjectionWire::new(marks_schema, fn(state) {
      match state {
        Null => marks([])
        _ => state
      }
    }),
    state_version=1,
  )
}

///|
/// Host-only counting unit over every event — the spec's `countUnit`
/// (`registry.spec.ts:73-80`).
fn count_unit() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "test/count",
    nonnegative_int_schema,
    fn(_header, _inherited) { jnum(0.0) },
    fn(state, _event) { jnum((as_int(state, "a count state") + 1).to_double()) },
    state_version=1,
  )
}

///|
/// The state transition of `test/stable-view`, shared by the unit builders
/// below. Source: `registry.spec.ts:91-95` — a `turn/start` bumps the revision
/// and SHARES the value reference; a `test/mark` replaces both.
fn stable_view_apply(state : Json, event : @session.SessionEvent) -> Json {
  let revision = revision_of(state) + 1
  match event.data {
    @session.TurnStart(_) =>
      Json::object(
        Map([
          ("revision", jnum(revision.to_double())),
          ("value", stable_value_of(state)),
        ]),
      )
    @session.Extension(name, payload) =>
      if name == "test/mark" {
        Json::object(
          Map([("revision", jnum(revision.to_double())), ("value", payload)]),
        )
      } else {
        state
      }
    _ => state
  }
}

///|
/// The initial `test/stable-view` state.
fn stable_view_init() -> Json {
  Json::object(Map([("revision", jnum(0.0)), ("value", marks([]))]))
}

///|
/// Client-visible unit whose view reuses its reference — the spec's
/// `stableViewUnit` (`registry.spec.ts:82-101`). The view is a parameter so a
/// case can count its calls, which is what `vi.fn()` does there.
fn stable_view_unit(
  view : (Json) -> Json,
) -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "test/stable-view",
    stable_view_schema,
    fn(_header, _inherited) { stable_view_init() },
    stable_view_apply,
    wire=@session_projection.ProjectionWire::new(marks_schema, view),
    state_version=1,
  )
}

///|
/// Host-only unit whose initial state proves the exact inherited cut — the
/// spec's `cutUnit` (`registry.spec.ts:103-110`).
fn cut_unit() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "test/cut",
    nonnegative_int_schema,
    fn(_header, inherited) { jnum(inherited.value.to_double()) },
    fn(state, _event) { state },
    state_version=1,
  )
}

///|
/// A client-visible counter: `state` is the event count multiplied by `step`.
/// The retained-reader cases need two units over one key with different fold
/// semantics, so the spec's `apply: state => state + 10` replacement
/// (`registration-reader.spec.ts:76`) has a place to live.
fn counter_unit(
  key : String,
  state_version : Int,
  step : Int,
) -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    key,
    nonnegative_int_schema,
    fn(_header, _inherited) { jnum(0.0) },
    fn(state, _event) {
      jnum((as_int(state, "a counter state") + step).to_double())
    },
    wire=@session_projection.ProjectionWire::new(nonnegative_int_schema, fn(
      state,
    ) {
      state
    }),
    state_version~,
  )
}

///|
/// A client-visible counter whose owner keeps it out of Session summaries —
/// the spec's `excludedUnit` (`summary.spec.ts:45-54`).
fn summary_excluded_unit() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "test/summary-excluded",
    nonnegative_int_schema,
    fn(_header, _inherited) { jnum(0.0) },
    fn(state, _event) {
      jnum((as_int(state, "a summary-excluded state") + 1).to_double())
    },
    wire=@session_projection.ProjectionWire::new(
      nonnegative_int_schema,
      fn(state) { state },
      summary=false,
    ),
    state_version=1,
  )
}

///|
/// The sorted copy of a key list, without mutating it.
fn sorted_strings(keys : Array[String]) -> Array[String] {
  let copy = keys.copy()
  copy.sort()
  copy
}

///|
/// The one service value a mounted test context carries.
enum TestService {
  Projections(@session_projection.SessionProjectionRegistry[TestService])
  /// The other service a mounted context carries, so a case can prove that a
  /// service value under the registry's name resolves to nothing when it is
  /// not the registry.
  Sessions(@session.SessionStore)
}

///|
/// The registry behind a service value, or `None` for another service.
fn unwrap_projections(
  service : TestService,
) -> @session_projection.SessionProjectionRegistry[TestService]? {
  match service {
    Projections(registry) => Some(registry)
    Sessions(_) => None
  }
}

///|
/// The spec's `harness()` (`registry.spec.ts:112-117`): a context carrying the
/// registry, plus the store the registry is driven by.
///
/// TS resolves the store through `ctx.sessions`; the port's store is a plain
/// value the host holds (see `projection.mbt`), so `mount` hands both back.
fn mount() -> (
  @cordis.Context[TestService],
  @session_projection.SessionProjectionRegistry[TestService],
  @session.SessionStore,
) {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let registry = @session_projection.SessionProjectionRegistry::new(ctx, store)
  let _ = expect_registered(
    registry.register_service(fn(registry) { Projections(registry) }),
  )
  (ctx, registry, store)
}

///|
/// A registered service, or an abort.
fn expect_registered(
  result : Result[@cordis.Disposable, @cordis.RegistryError],
) -> @cordis.Disposable {
  match result {
    Ok(dispose) => dispose
    Err(_) => abort("expected the service to register")
  }
}

///|
/// A created session, or an abort — the spec's `ctx.sessions.create()`.
fn create_session(store : @session.SessionStore) -> @session.Session {
  store.create() catch {
    @session.SessionError::Rejected(message) =>
      abort("session creation rejected: \{message}")
    @session.SessionError::SessionForkError(message, _) =>
      abort("session fork rejected: \{message}")
  }
}

///|
/// A session created over a fork-inherited prefix, or an abort — the spec's
/// `ctx.sessions.create(id, {seed, inheritedEventCount, meta})`
/// (`registry.spec.ts:169-177`).
fn create_seeded_session(
  store : @session.SessionStore,
  id : String,
  seed : Array[@session.SessionEvent],
  inherited_event_count : Int,
  is_seeded : Bool,
) -> @session.Session {
  store.create(
    id=sid(id),
    options=@session.Created({
      seed: Some(seed),
      inherited_event_count: Some(off(inherited_event_count)),
      meta: Some({
        cwd: None,
        parent_session: None,
        created_at: None,
        is_seeded: Some(is_seeded),
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    @session.SessionError::Rejected(message) =>
      abort("session creation rejected: \{message}")
    @session.SessionError::SessionForkError(message, _) =>
      abort("session fork rejected: \{message}")
  }
}

///|
/// A detached session over a seed, or an abort — the spec's `Session.create`
/// (`registry.spec.ts:188-193`).
fn create_prepared_session(
  id : String,
  seed : Array[@session.SessionEvent],
  header : @session.SessionHeader,
  inherited_event_count : Int,
) -> @session.Session {
  @session.Session::create(
    sid(id),
    seed~,
    header~,
    inherited_event_count=off(inherited_event_count),
  ) catch {
    @session.SessionError::Rejected(message) =>
      abort("session creation rejected: \{message}")
    @session.SessionError::SessionForkError(message, _) =>
      abort("session fork rejected: \{message}")
  }
}

///|
/// Append one `test/mark`, or an abort.
fn append_mark(
  session : @session.Session,
  values : Array[String],
) -> @session.SessionEvent {
  mark(session, values) catch {
    @session.SessionError::Rejected(message) =>
      abort("mark rejected: \{message}")
    @session.SessionError::SessionForkError(message, _) =>
      abort("mark rejected: \{message}")
  }
}

///|
/// Append one `turn/start`, or an abort.
fn append_turn(session : @session.Session, turn : Int) -> @session.SessionEvent {
  append_turn_start(session, turn) catch {
    @session.SessionError::Rejected(message) =>
      abort("turn rejected: \{message}")
    @session.SessionError::SessionForkError(message, _) =>
      abort("turn rejected: \{message}")
  }
}

///|
/// The message of a registry rejection, or an abort when the call succeeded —
/// the spec's `expect(() => ...).toThrow(...)` (`registry.spec.ts:490`).
fn rejection(
  body : () -> Unit raise @session_projection.ProjectionError,
) -> String {
  try {
    body()
    abort("expected a projection rejection")
  } catch {
    @session_projection.Rejected(message) => message
  }
}

///|
/// One snapshot, or an abort — the spec's bare `ctx.sessionProjections.snapshot(...)`.
fn snapshot_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
) -> @session_projection.ProjectionSnapshot {
  registry.snapshot(session) catch {
    @session_projection.Rejected(message) =>
      abort("snapshot rejected: \{message}")
  }
}

///|
/// One key-selected snapshot, or an abort.
fn snapshot_keys_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
  keys : Array[String],
) -> @session_projection.ProjectionSnapshot {
  registry.snapshot(session, keys~) catch {
    @session_projection.Rejected(message) =>
      abort("snapshot rejected: \{message}")
  }
}

///|
/// One cached snapshot, or an abort.
fn cached_snapshot_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
) -> @session_projection.ProjectionSnapshot? {
  registry.cached_snapshot(session) catch {
    @session_projection.Rejected(message) =>
      abort("cached snapshot rejected: \{message}")
  }
}

///|
/// One key-selected cached snapshot, or an abort.
fn cached_snapshot_keys_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
  keys : Array[String],
) -> @session_projection.ProjectionSnapshot? {
  registry.cached_snapshot(session, keys~) catch {
    @session_projection.Rejected(message) =>
      abort("cached snapshot rejected: \{message}")
  }
}

///|
/// One host state, or an abort.
fn state_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
  key : String,
) -> Json? {
  registry.state_of(session, key) catch {
    @session_projection.Rejected(message) =>
      abort("state read rejected: \{message}")
  }
}

///|
/// One checkpoint, or an abort.
fn checkpoint_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
) -> @session_projection.ProjectionCheckpoint {
  registry.checkpoint(session) catch {
    @session_projection.Rejected(message) =>
      abort("checkpoint rejected: \{message}")
  }
}

///|
/// One checkpoint view, or an abort.
fn view_checkpoint_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  rows : @session_projection.ProjectionCheckpoint,
) -> Map[String, Json] {
  registry.view_checkpoint(rows) catch {
    @session_projection.Rejected(message) =>
      abort("viewCheckpoint rejected: \{message}")
  }
}

///|
/// One key-selected checkpoint view, or an abort.
fn view_checkpoint_keys_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  rows : @session_projection.ProjectionCheckpoint,
  keys : Array[String],
) -> Map[String, Json] {
  registry.view_checkpoint(rows, keys~) catch {
    @session_projection.Rejected(message) =>
      abort("viewCheckpoint rejected: \{message}")
  }
}

///|
/// One cold read, or an abort.
fn restore_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  rows : @session_projection.ProjectionCheckpoint,
  events : Array[@session.SessionEvent],
  base_seq : Int,
  inherited_event_count? : Int,
) -> @session_projection.ProjectionRestore {
  let inherited = match inherited_event_count {
    Some(count) => count
    None => 0
  }
  registry.restore(
    rows,
    events,
    off(base_seq),
    restore_header(),
    off(inherited),
  ) catch {
    @session_projection.Rejected(message) =>
      abort("restore rejected: \{message}")
  }
}

///|
/// One hydration, or an abort.
fn hydrate_of(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
  rows : @session_projection.ProjectionCheckpoint,
  events : Array[@session.SessionEvent],
  base_seq : Int,
) -> @session_projection.ProjectionSnapshot {
  registry.hydrate(session, rows, events, off(base_seq)) catch {
    @session_projection.Rejected(message) =>
      abort("hydrate rejected: \{message}")
  }
}

///|
/// One registered unit's retained reader, or an abort.
fn register_unit(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  definition : @session_projection.ProjectionDefinition,
) -> @session_projection.ProjectionHandle {
  registry.register(definition) catch {
    @session_projection.Rejected(message) =>
      abort("registration rejected: \{message}")
  }
}

///|
/// Register a unit, discarding its disposer.
fn install(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  definition : @session_projection.ProjectionDefinition,
) -> Unit {
  let _ = register_unit(registry, definition)
}

///|
/// The keys of a value map, sorted — a Map has no order to assert on.
fn sorted_keys(values : Map[String, Json]) -> Array[String] {
  let keys : Array[String] = []
  for key, _ in values {
    keys.push(key)
  }
  keys.sort()
  keys
}

///|
/// The keys of a checkpoint, sorted.
fn sorted_row_keys(
  rows : @session_projection.ProjectionCheckpoint,
) -> Array[String] {
  let keys : Array[String] = []
  for key, _ in rows {
    keys.push(key)
  }
  keys.sort()
  keys
}

///|
/// One value from a map, or an abort.
fn value_at(values : Map[String, Json], key : String) -> Json {
  match values.get(key) {
    Some(value) => value
    None =>
      abort(
        "no value for key \{key}; present: \{sorted_keys(values).join(",")}",
      )
  }
}

///|
/// One row from a checkpoint, or an abort.
fn row_at(
  rows : @session_projection.ProjectionCheckpoint,
  key : String,
) -> @session_projection.ProjectionCheckpointRow {
  match rows.get(key) {
    Some(row) => row
    None =>
      abort(
        "no row for key \{key}; present: \{sorted_row_keys(rows).join(",")}",
      )
  }
}

///|
/// The integer a registration's checkpoint row is watermarked at.
fn row_index(row : @session_projection.ProjectionCheckpointRow) -> Int {
  match row.seq {
    @session.BeforeFirst => -1
    @session.At(seq) => seq.value
  }
}
