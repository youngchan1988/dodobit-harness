// Session-projection contracts: the unit definition a domain contributes, the
// read cut a carrier consumes, and the checkpoint row a durable cache stores.
//
// Ported from deepseek-harness `packages/session/session-projection/src/types.ts`
// (24 lines) and the type declarations of `src/index.ts:40-156`.
//
// # Deviations from the TS source, all deliberate
//
// **The two merge-extensible type tables collapse into the string key.** TS
// declares `SessionProjectionMap` / `SessionProjectionStateMap` as empty
// interfaces that domain packages extend by `declare module` augmentation, so
// `ProjectionDefinition<K, S>` is keyed by a type-level key and carries the
// per-key state type `S` (`index.ts:48-93`). A MoonBit module cannot be reopened
// and imports are not part of the module identity (`types.ts:1-6` explains that
// the whole outlet exists so two import paths land on one table), so the
// augmentation mechanism has no counterpart and the port drops both tables: a
// unit is named by its `key : String` field and its state is the JSON domain
// type below. What the tables bought at runtime is preserved — a key is unique
// per registry, a duplicate key with a different `stateVersion` is refused, and
// `wire` presence is what makes a key client-visible (`index.ts:345`) — and the
// one thing lost is the compile-time guarantee that two packages agree on one
// state type for one key, which the registration-time `stateVersion` check now
// carries alone.
//
// **The host state table is gone upstream too, and the port never had one.**
// rc.3's `ff731c72de` deleted `SessionProjectionStateMap` (the host fold-state
// table) from `types.ts` and replaced the remaining type mechanics with the
// summary-only family: `SessionProjectionSummaryExcluded` (a type-only mark), and
// the derived `SessionProjectionViewValue` / `SessionProjectionViewValues` /
// `SessionProjectionSummaryExcludedKey` / `SessionProjectionSummaryValues`
// aliases. All of those are type-level: the mark never exists at runtime; the
// one runtime fact is the `summary: false` a unit declares on its wire block
// (see `ProjectionWire` below and `SessionProjectionRegistry::summary_keys`),
// and the summary key set is derived from that field. The port's deviation
// recorded above (both tables dropped, keys are plain strings, state is JSON)
// therefore now matches what TS retains as a single client-view table; nothing
// beyond the `summary` field needs porting.
//
// **State is `@util.JsonValue`, not a type parameter.** TS keeps the live state
// as the unit's own `S` and only serializes at the checkpoint boundary. The
// unit contract already says `state` MUST be plain JSON (`index.ts:45-46`, the
// persisted-cache precondition), so the port takes the domain type the contract
// already names: `init` / `apply` / `view` are `Json`-to-`Json` functions and
// the TS private `ErasedDefinition` (`index.ts:140-147`) — the type-erased view
// the drive works through — collapses into `ProjectionDefinition` itself, since
// there is no longer a typed form to erase from.
//
// **Validation is an explicit predicate, not a `zod` schema.** `stateSchema` /
// `viewSchema` are `ZodType`s in TS and their `parse` both validates and
// NORMALIZES (unknown keys are stripped, `.default()` fills, coercions apply).
// The port has no `zod`, so the contract is `(Json) -> Result[Unit, String]`:
// accept or reject. A validator therefore cannot rewrite the stored state, which
// is a deliberate narrowing — the RFC's units are written against whole values
// they themselves produced, and `restore` folds the stored JSON as-is rather
// than a re-normalized copy. The rejection message is the validator's own text;
// TS reports a `ZodError` whose rendering has no port.
//
// **Identity replaces `Object.is`.** The Object.is gates at `index.ts:647`,
// `:682` and `:691` are the drive's core ("an unchanged state reference produces
// zero downstream work"), so the port needs an equality that is reference
// identity for containers and value identity for primitives. `json_identity`
// below is exactly that; see its own note.
//
// **A cursor is `SessionSeqCursor`, not `-1`.** The TS declarations spell the
// watermark `SessionSeqCursor` (`index.ts:114`, `:131`, `:351`) and the `-1`
// sentinel is that type's own encoding, which the session package already ports
// as the two-variant enum. The port uses `@session.SessionSeqCursor` throughout.

///|
/// The `sessionProjections` service name a context provides the registry under.
/// Source: `index.ts:208` — `super(ctx, 'sessionProjections')`.
pub let session_projections_service : String = "sessionProjections"

///|
/// One domain's client view: the schema its wire payload must satisfy and the
/// read-side projection that produces it.
///
/// Source: `index.ts:73-85` — the `wire` block of `ProjectionDefinition`. TS
/// types the `wire` block as `never` for a key that is not in
/// `SessionProjectionMap`, which is the type-level half of "host-only"; the port
/// keeps the runtime half, which is `wire is None`.
pub(all) struct ProjectionWire {
  /// Validates the wire payload before it leaves the host.
  view_schema : (Json) -> Result[Unit, String]
  /// State → wire payload. The live drive keeps the two latest raw results and
  /// compares them with `json_identity`; an object-valued view MUST reuse its
  /// reference to suppress publication across internal-only state changes.
  view : (Json) -> Json
  /// Whether a Session summary carries this unit; omitted means `true`.
  /// A unit declares `false` to keep its value out of summary reads; the
  /// summary key set (`summary_keys`) skips exactly those keys. Sharing a key
  /// across registrations with different marks is refused at registration.
  /// Source: `index.ts:104-111` — the `wire.summary` field, `@default true`.
  summary : Bool
}

///|
/// Build one client view.
pub fn ProjectionWire::new(
  view_schema : (Json) -> Result[Unit, String],
  view : (Json) -> Json,
  summary? : Bool = true,
) -> ProjectionWire {
  { view_schema, view, summary, }
}

///|
/// One domain's state-driven computation unit: a pure synchronous fold plus
/// declarations and an optional client view — never an opaque getter.
/// Source: `index.ts:48-93` `ProjectionDefinition`.
///
/// The framework drives `apply` on every committed session event; the domain
/// holds no subscriptions and owns only the computation. All functions MUST be
/// synchronous (an async unit would tear the carriers' consistency cut), and
/// `state` MUST be plain JSON (the persisted-cache precondition this package's
/// file header turns into a type).
pub(all) struct ProjectionDefinition {
  /// The projection key this unit owns. The TS `K extends keyof
  /// SessionProjectionStateMap`; see the header for why it is a plain string.
  key : String
  /// Validates persisted state before it seeds a fold.
  state_schema : (Json) -> Result[Unit, String]
  /// State for the empty log and its immutable Session metadata. The second
  /// argument is the exact fork-inherited prefix length.
  init : (@session.SessionHeader, @session.SessionLogOffset) -> Json
  /// Pure transition: previous state + one committed event → next state. A
  /// unit uninterested in an event MUST return the same state reference.
  apply : (Json, @session.SessionEvent) -> Json
  /// Client view. `None` for host-only units, which are omitted from client
  /// snapshots and checkpointed like every other unit.
  wire : ProjectionWire?
  /// Non-negative persisted-cache invalidation version. Bump when state fields
  /// or fold semantics change, except for optional additions whose absence
  /// preserves historical meaning and whose old-checkpoint suffix replay
  /// matches full replay. Test that equivalence before retaining a version;
  /// schema acceptance alone is insufficient.
  /// Source: `index.ts:124-129` `stateVersion`.
  state_version : Int
}

///|
/// Build one unit definition.
pub fn ProjectionDefinition::new(
  key : String,
  state_schema : (Json) -> Result[Unit, String],
  init : (@session.SessionHeader, @session.SessionLogOffset) -> Json,
  apply : (Json, @session.SessionEvent) -> Json,
  wire? : ProjectionWire,
  state_version~ : Int,
) -> ProjectionDefinition {
  { key, state_schema, init, apply, wire, state_version, }
}

///|
/// One consistent read cut over every registered client-visible unit for one
/// session. `as_of_seq` is the shared watermark — the seq of the last event
/// every value reflects (`BeforeFirst` for an empty log).
/// Source: `index.ts:112-117` `ProjectionSnapshot`.
pub(all) struct ProjectionSnapshot {
  /// Seq of the last event the values reflect; `BeforeFirst` for an empty log.
  as_of_seq : @session.SessionSeqCursor
  /// Whole current client value per registered key.
  values : Map[String, Json]
}

///|
/// Build one read cut.
pub fn ProjectionSnapshot::new(
  as_of_seq : @session.SessionSeqCursor,
  values : Map[String, Json],
) -> ProjectionSnapshot {
  { as_of_seq, values, }
}

///|
/// One unit's checkpoint: its internal state, the seq of the last event folded
/// into it, and the unit `state_version` that produced it — the persisted
/// projection-cache row `(sessionId, key, ver, seq, val)` minus the two outer
/// keys. A row is never authoritative, only a fold shortcut: `restore` discards
/// it on a version mismatch or when it claims events past the stored log end.
/// Source: `index.ts:127-134` `ProjectionCheckpointRow`.
pub(all) struct ProjectionCheckpointRow {
  /// The registering unit's `state_version` at fold time.
  ver : Int
  /// Seq of the last event folded into `val`; `BeforeFirst` for the empty log.
  seq : @session.SessionSeqCursor
  /// The unit's internal state — plain JSON by the unit contract.
  val : Json
}

///|
/// Build one checkpoint row.
pub fn ProjectionCheckpointRow::new(
  ver : Int,
  seq : @session.SessionSeqCursor,
  val : Json,
) -> ProjectionCheckpointRow {
  { ver, seq, val, }
}

///|
/// Checkpoint rows keyed by projection key (one session's persisted cache
/// value). Source: `index.ts:137` `ProjectionCheckpoint`.
pub type ProjectionCheckpoint = Map[String, ProjectionCheckpointRow]

///|
/// Change-feed listener: one unit's raw `view` result changed by
/// `json_identity` for one session. `value` is the schema-validated output;
/// `seq` is the unit's watermark at emission (the seq of the event that caused
/// the change).
/// Source: `index.ts:100-105` `ProjectionChangeListener`.
pub type ProjectionChangeListener = (
  @session.Session,
  String,
  Json,
  @session.SessionSeq,
) -> Unit

///|
/// A cold read's two results: the cut at the supplied log end and the refreshed
/// checkpoint rows at that cut, ready for a durable write-back.
/// Source: `index.ts:501-502` — the inline return type of `restore`.
pub(all) struct ProjectionRestore {
  snapshot : ProjectionSnapshot
  checkpoint : ProjectionCheckpoint
}

///|
/// Build one cold-read result.
pub fn ProjectionRestore::new(
  snapshot : ProjectionSnapshot,
  checkpoint : ProjectionCheckpoint,
) -> ProjectionRestore {
  { snapshot, checkpoint, }
}

///|
/// The rejection every registry failure raises: a unit contract violation
/// (missing seq, schema mismatch, a requested view on a host-only key) or a
/// registration conflict. TS throws a plain `Error` at each of these sites; the
/// port gives them one named error so a caller can tell a registry failure from
/// a session failure.
pub(all) suberror ProjectionError {
  Rejected(String)
}

///|
/// The failure message, without the `Error:` prefix a JS `String(error)`
/// renders.
pub fn ProjectionError::message(self : ProjectionError) -> String {
  match self {
    Rejected(message) => message
  }
}

///|
/// The inclusive cursor immediately before a log offset — the cursor an empty
/// log at that offset ends on.
/// Source: `index.ts:177-179` `cursorBefore`.
pub fn cursor_before(
  offset : @session.SessionLogOffset,
) -> @session.SessionSeqCursor {
  cursor_before_index(offset.value)
}

///|
/// The inclusive cursor immediately before log position `value`.
/// Package-private: the two branded spellings above and the seq-typed call
/// sites in `projection.mbt` all reduce to this.
fn cursor_before_index(value : Int) -> @session.SessionSeqCursor {
  if value == 0 {
    @session.BeforeFirst
  } else {
    @session.At(seq_of(value - 1))
  }
}

///|
/// The integer a cursor stands for: `-1` before the first event, otherwise the
/// absolute sequence number. The port's read side of the TS `-1` sentinel, so
/// the ordering comparisons the drive performs keep the TS spelling
/// (`cell.observedSeq >= throughSeq`, `index.ts:639`).
pub fn cursor_index(cursor : @session.SessionSeqCursor) -> Int {
  match cursor {
    @session.BeforeFirst => -1
    @session.At(seq) => seq.value
  }
}

///|
/// Re-admit a sequence number the caller has already bounded.
///
/// `@session.session_seq` validates because it is a public mint; every call
/// site here passes a value derived from a live cursor or a log length, both of
/// which are non-negative by construction, so the rejection arm is unreachable.
/// Aborting rather than raising keeps the drive's fallible paths down to the
/// ones that carry a real message.
fn seq_of(value : Int) -> @session.SessionSeq {
  match @session.session_seq(value) {
    Ok(seq) => seq
    Err(_) => abort("session projection sequence number is negative: \{value}")
  }
}

///|
/// Re-admit a log offset the caller has already bounded. Same argument as
/// `seq_of`.
fn offset_of(value : Int) -> @session.SessionLogOffset {
  match @session.session_log_offset(value) {
    Ok(offset) => offset
    Err(_) => abort("session projection log offset is negative: \{value}")
  }
}

///|
/// Whether two live values are the same value, in the sense the drive's
/// `Object.is` gates use.
///
/// Source: the three `Object.is` gates (`index.ts:647`, `:682`, `:691`). For a
/// JSON container the answer is the payload's physical identity, which is what
/// `Object.is` reports for two JS objects — `Json::array` / `Json::object` mint
/// a fresh enum value per call, so comparing the enum itself would call two
/// views of one container different whenever the unit rebuilt the wrapper.
/// `util/values.mbt` established the same reading for the same reason (see its
/// `same_container`).
///
/// For a primitive the answer is value equality, because `Json` has no identity
/// to compare: `Object.is` on a JS number or string IS value equality except
/// for the two cases the JSON domain excludes — `NaN` differs from itself and
/// `-0` differs from `0` — and `util`'s lossless-JSON walk rejects both, so no
/// value the unit contract admits is misjudged here.
pub fn json_identity(left : Json, right : Json) -> Bool {
  match (left, right) {
    (Array(left_items), Array(right_items)) =>
      physical_equal(left_items, right_items)
    (Object(left_entries), Object(right_entries)) =>
      physical_equal(left_entries, right_entries)
    _ => left == right
  }
}

///|
/// The same identity for the fixed two-slot view buffer, whose empty slots are
/// the port's `undefined`. `Object.is(undefined, undefined)` is `true`, so two
/// empty slots are identical and a slot that fills after one was empty is not.
fn view_identity(left : Json?, right : Json?) -> Bool {
  match (left, right) {
    (None, None) => true
    (Some(left), Some(right)) => json_identity(left, right)
    _ => false
  }
}

///|
/// The TS `JSON.stringify(key)` spelling of a projection key: the bare key in
/// double quotes. Every registry message quotes its key this way
/// (`index.ts:271`, `:280`, `:516`, `:529`, `:644`, `:709`); the port keeps the
/// quotes because they are what makes either side of the check point at a key
/// rather than at text inside it.
fn quoted(key : String) -> String {
  "\"" + key + "\""
}
