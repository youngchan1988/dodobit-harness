// Adjacent migration planning for the single supported edge, v3 -> v4.
//
// Ported from deepseek-harness
// `packages/session/session-format/src/chain.ts` (255 lines).
//
// Deviations from the TS source, all deliberate:
// - The upstream chain compiles every adjacent edge from v0 to the current
//   version and refuses to construct when one is missing. This port keeps only
//   `v3 -> v4`, so completeness cannot be a construction-time rule: it would
//   reject the only edge the build has. Construction still validates names and
//   adjacency; a request whose source version is lower than the first declared
//   edge is refused as `Unsupported` from `plan`, which is the "no migration
//   for this released version" outcome the plan asks for.
// - `SessionFormatMigration` and `SessionFormatStage` are structs of function
//   values instead of interfaces. The chain only ever forwards calls, so the
//   behavior is the same and a concrete edge (`session-format-v3-to-v4`) can be
//   built as one value in the stage that adds it.
// - `SessionFormatEventRun` (compact runs) has no counterpart. The TS chain
//   threads runs through stages so a migration can avoid expanding them, but
//   nothing in this build produces a run: the v3 codec emits events. The stage
//   interface therefore carries only `transform_event`, and the field is added
//   with the edge that would use it.
// - Stage and header failures are classified as `Unsupported(<edge> refuses
//   this format vN Session: <detail>)`. TS threw
//   `SessionFormatUnsupportedMigrationError` with an attached `cause`; MoonBit
//   has no error chaining, so the detail is folded into the message (the
//   message text the specs assert on is preserved).

///|
/// Whether a stage consumes physical decode output or a prior stage's output.
/// Source: `types.ts:78` `sourceKind`.
pub(all) enum SessionFormatSourceKind {
  Decoded
  Transformed
} derive(Eq, Debug)

///|
/// Headers and inherited cut supplied when one adjacent body stage is created.
/// Source: `types.ts:70` `SessionFormatMigrationStageInput`.
pub(all) struct SessionFormatStageInput {
  source_header : SessionFormatHeader
  target_header : SessionFormatHeader
  /// Inherited prefix length in source coordinates, or `None` until body
  /// decoding completes.
  source_inherited_event_count : Int?
  source_kind : SessionFormatSourceKind
}

///|
/// Synchronous output channel owned by a compiled stream.
/// Source: `types.ts:164` `SessionFormatMigrationContext`.
pub(all) struct SessionFormatContext {
  emit_event : (SessionFormatEvent) -> Unit
}

///|
/// Stateful adjacent migration stage used by streaming restores.
/// Source: `types.ts:178` `SessionFormatMigrationStage`.
pub(all) struct SessionFormatStage {
  /// Target inherited cut when it is unchanged and known before EOF.
  header_inherited_event_count : Int?
  /// Transform one source event and synchronously emit every settled target
  /// item.
  transform_event : (SessionFormatEvent, SessionFormatContext) -> Result[
    Unit,
    SessionFormatError,
  ]
  /// Emit trailing target items and return the exact target inherited cut.
  finish : (SessionFormatContext) -> Result[Int, SessionFormatError]
}

///|
/// One independently maintained adjacent streaming migration.
/// Source: `types.ts:51` `SessionFormatMigration`.
pub(all) struct SessionFormatMigration {
  name : String
  from_version : Int
  to_version : Int
  migrate_header : (SessionFormatHeader) -> Result[
    SessionFormatHeader,
    SessionFormatError,
  ]
  create_stage : (SessionFormatStageInput) -> Result[
    SessionFormatStage,
    SessionFormatError,
  ]
  validate_target_header : (SessionFormatHeader) -> Result[
    Unit,
    SessionFormatError,
  ]
}

///|
/// Pure adjacent planner.
/// Source: `types.ts:96` `SessionFormatChain`.
pub(all) struct SessionFormatChain {
  current_version : Int
  migrations : Array[SessionFormatMigration]
  restore_current_header : (SessionFormatHeader) -> Result[
    SessionFormatHeader,
    SessionFormatError,
  ]
}

///|
/// One compiled stage with the declaration that owns it.
struct CompiledStage {
  migration : SessionFormatMigration
  stage : SessionFormatStage
}

///|
/// One composed migration stream that emits settled current events to its
/// owner.
/// Source: `types.ts:196` `SessionFormatMigrationStream`.
pub struct SessionFormatStream {
  header : SessionFormatHeader
  stages : Array[CompiledStage]
  source_inherited_event_count : Int?
  output : SessionFormatContext
}

///|
/// The current logical header a stream will produce.
pub fn SessionFormatStream::header(
  self : SessionFormatStream,
) -> SessionFormatHeader {
  self.header
}

///|
/// Validate and freeze one adjacent migration declaration.
/// Source: `chain.ts:25` `defineSessionFormatMigration`.
pub fn define_session_format_migration(
  migration : SessionFormatMigration,
) -> Result[SessionFormatMigration, SessionFormatError] {
  Ok(define_session_format_migration_raise(migration)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `define_session_format_migration`.
fn define_session_format_migration_raise(
  migration : SessionFormatMigration,
) -> SessionFormatMigration raise SessionFormatError {
  if migration.name.length() == 0 {
    raise Invalid("Session migration name must be a non-empty string")
  }
  if migration.from_version < 0 {
    raise Invalid(
      migration.name + " fromVersion must be a non-negative safe integer",
    )
  }
  if migration.to_version < 0 {
    raise Invalid(
      migration.name + " toVersion must be a non-negative safe integer",
    )
  }
  if migration.to_version != migration.from_version + 1 {
    raise Invalid(
      migration.name +
      " must declare adjacent v" +
      migration.from_version.to_string() +
      "->v" +
      (migration.from_version + 1).to_string(),
    )
  }
  migration
}

///|
/// Compile a unique, complete adjacent migration chain.
/// Source: `chain.ts:46` `createSessionFormatChain`.
pub fn create_session_format_chain(
  current_version : Int,
  migrations : Array[SessionFormatMigration],
  restore_current_header : (SessionFormatHeader) -> Result[
    SessionFormatHeader,
    SessionFormatError,
  ],
) -> Result[SessionFormatChain, SessionFormatError] {
  Ok(
    create_session_format_chain_raise(
      current_version, migrations, restore_current_header,
    ),
  ) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `create_session_format_chain`.
fn create_session_format_chain_raise(
  current_version : Int,
  migrations : Array[SessionFormatMigration],
  restore_current_header : (SessionFormatHeader) -> Result[
    SessionFormatHeader,
    SessionFormatError,
  ],
) -> SessionFormatChain raise SessionFormatError {
  if current_version < 0 {
    raise Invalid(
      "current Session format version must be a non-negative safe integer",
    )
  }
  let validated : Array[SessionFormatMigration] = []
  let from_versions : Array[Int] = []
  let names : Array[String] = []
  for candidate in migrations {
    let migration = define_session_format_migration_raise(candidate)
    if from_versions.contains(migration.from_version) {
      raise Invalid(
        "Session migration v" +
        migration.from_version.to_string() +
        "->v" +
        migration.to_version.to_string() +
        " is duplicated",
      )
    }
    if names.contains(migration.name) {
      raise Invalid(
        "Session migration name " +
        json_quote(migration.name) +
        " is duplicated",
      )
    }
    if migration.from_version >= current_version {
      raise Invalid(
        "Session migration from v" +
        migration.from_version.to_string() +
        " does not lead to current v" +
        current_version.to_string(),
      )
    }
    from_versions.push(migration.from_version)
    names.push(migration.name)
    validated.push(migration)
  }
  { current_version, migrations: validated, restore_current_header, }
}

///|
/// The raising body of `plan`.
fn SessionFormatChain::plan_raise(
  self : SessionFormatChain,
  from_version : Int,
) -> Array[SessionFormatMigration] raise SessionFormatError {
  if from_version < 0 {
    raise Invalid(
      "stored Session format version must be a non-negative safe integer",
    )
  }
  if from_version > self.current_version {
    raise Unsupported(
      "stored Session uses newer format v" +
      from_version.to_string() +
      "; this build writes v" +
      self.current_version.to_string(),
    )
  }
  let ordered : Array[SessionFormatMigration] = []
  for version in from_version..<self.current_version {
    let mut found : SessionFormatMigration? = None
    for migration in self.migrations {
      if migration.from_version == version {
        found = Some(migration)
      }
    }
    match found {
      Some(migration) => ordered.push(migration)
      None =>
        raise Unsupported(
          "Session migration v" +
          version.to_string() +
          "->v" +
          (version + 1).to_string() +
          " is missing",
        )
    }
  }
  ordered
}

///|
/// Compile the complete migration stage chain for one decoded source artifact.
/// Source: `chain.ts:100` `createStream`.
pub fn SessionFormatChain::create_stream(
  self : SessionFormatChain,
  header : SessionFormatHeader,
  inherited_event_count : Int?,
  output : SessionFormatContext,
) -> Result[SessionFormatStream, SessionFormatError] {
  Ok(self.create_stream_raise(header, inherited_event_count, output)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `create_stream`.
fn SessionFormatChain::create_stream_raise(
  self : SessionFormatChain,
  header : SessionFormatHeader,
  inherited_event_count : Int?,
  output : SessionFormatContext,
) -> SessionFormatStream raise SessionFormatError {
  let validated_cut = match inherited_event_count {
    Some(cut) => {
      if cut < 0 {
        raise Invalid(
          "Session inherited event count must be a non-negative safe integer",
        )
      }
      Some(cut)
    }
    None => None
  }
  let plan = self.plan_raise(header.version)
  let mut current_header = header
  let mut cut = validated_cut
  let stages : Array[CompiledStage] = []
  for index, migration in plan {
    let target_header = advance_header(migration, current_header)
    let stage = match
      (migration.create_stage)({
        source_header: current_header,
        target_header,
        source_inherited_event_count: cut,
        source_kind: if index == 0 {
          Decoded
        } else {
          Transformed
        },
      }) {
      Ok(stage) => stage
      Err(error) => raise refuse(migration, error)
    }
    current_header = target_header
    stages.push({ migration, stage, })
    cut = stage.header_inherited_event_count
  }
  {
    header: current_header,
    stages,
    source_inherited_event_count: validated_cut,
    output,
  }
}

///|
/// Convert one supported header to the current logical representation.
/// Source: `chain.ts:131` `migrateHeader`.
pub fn SessionFormatChain::migrate_header(
  self : SessionFormatChain,
  header : SessionFormatHeader,
) -> Result[SessionFormatHeader, SessionFormatError] {
  Ok(self.migrate_header_raise(header)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `migrate_header`.
fn SessionFormatChain::migrate_header_raise(
  self : SessionFormatChain,
  header : SessionFormatHeader,
) -> SessionFormatHeader raise SessionFormatError {
  let plan = self.plan_raise(header.version)
  let mut current = header
  for migration in plan {
    current = advance_header(migration, current)
  }
  let restored = match (self.restore_current_header)(current) {
    Ok(restored) => restored
    Err(error) => raise refuse_header_restore(error)
  }
  if restored.version != self.current_version {
    raise Invalid(
      "current Session header restorer returned v" +
      restored.version.to_string() +
      "; expected v" +
      self.current_version.to_string(),
    )
  }
  restored
}

///|
/// Advance one header across one adjacent edge, validating the result.
/// Source: `chain.ts:153` `advanceHeader`.
fn advance_header(
  migration : SessionFormatMigration,
  source : SessionFormatHeader,
) -> SessionFormatHeader raise SessionFormatError {
  let target = match (migration.migrate_header)(source) {
    Ok(target) => target
    Err(error) => raise refuse(migration, error)
  }
  if target.version != migration.to_version {
    raise Invalid(
      migration.name +
      " header returned v" +
      target.version.to_string() +
      "; expected v" +
      migration.to_version.to_string(),
    )
  }
  match (migration.validate_target_header)(target) {
    Ok(_) => ()
    Err(error) => raise refuse(migration, error)
  }
  target
}

///|
/// Feed one event through every stage and deliver the settled events to the
/// stream's owner.
/// Source: `chain.ts:203` `emitEvent` and `:252` `finish`.
pub fn SessionFormatStream::emit_event(
  self : SessionFormatStream,
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(self.emit_event_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `emit_event`.
fn SessionFormatStream::emit_event_raise(
  self : SessionFormatStream,
  event : SessionFormatEvent,
) -> Unit raise SessionFormatError {
  let mut items : Array[SessionFormatEvent] = [event]
  for compiled in self.stages {
    let output : Array[SessionFormatEvent] = []
    let context : SessionFormatContext = {
      emit_event: fn(value) { output.push(value) },
    }
    for item in items {
      match (compiled.stage.transform_event)(item, context) {
        Ok(_) => ()
        Err(error) => raise refuse(compiled.migration, error)
      }
    }
    items = output
  }
  for item in items {
    (self.output.emit_event)(item)
  }
}

///|
/// Settle every stage and return the exact current inherited cut.
/// Source: `chain.ts:243` `finish`.
pub fn SessionFormatStream::finish(
  self : SessionFormatStream,
) -> Result[Int, SessionFormatError] {
  Ok(self.finish_raise()) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `finish`.
fn SessionFormatStream::finish_raise(
  self : SessionFormatStream,
) -> Int raise SessionFormatError {
  let mut inherited_event_count = self.source_inherited_event_count
  let mut items : Array[SessionFormatEvent] = []
  for compiled in self.stages {
    let output : Array[SessionFormatEvent] = []
    let context : SessionFormatContext = {
      emit_event: fn(value) { output.push(value) },
    }
    // Trailing items produced by the previous stage's `finish` travel through
    // this stage before it settles its own tail.
    for item in items {
      match (compiled.stage.transform_event)(item, context) {
        Ok(_) => ()
        Err(error) => raise refuse(compiled.migration, error)
      }
    }
    let target_cut = match (compiled.stage.finish)(context) {
      Ok(cut) => cut
      Err(error) => raise refuse(compiled.migration, error)
    }
    if target_cut < 0 {
      raise Invalid(
        compiled.migration.name +
        " finished with a non-negative safe integer inherited cut",
      )
    }
    match compiled.stage.header_inherited_event_count {
      Some(predeclared) =>
        if predeclared != target_cut {
          raise Invalid(
            compiled.migration.name + " changed its predeclared inherited cut",
          )
        }
      None => ()
    }
    inherited_event_count = Some(target_cut)
    items = output
  }
  for item in items {
    (self.output.emit_event)(item)
  }
  match inherited_event_count {
    Some(cut) => cut
    None =>
      raise Invalid(
        "finished Session inherited event count must be a non-negative safe integer",
      )
  }
}

///|
/// Classify one edge failure as an unsupported migration, preserving an
/// explicit refusal.
/// Source: `chain.ts:248` `throwUnsupportedRefusal`.
fn refuse(
  migration : SessionFormatMigration,
  error : SessionFormatError,
) -> SessionFormatError {
  match error {
    Unsupported(_) => error
    Invalid(detail) =>
      Unsupported(
        migration.name +
        " refuses this format v" +
        migration.from_version.to_string() +
        " Session: " +
        detail,
      )
  }
}

///|
/// Classify a current-header restoration failure.
fn refuse_header_restore(error : SessionFormatError) -> SessionFormatError {
  match error {
    Unsupported(_) => error
    Invalid(detail) =>
      Unsupported("current Session header restoration: " + detail)
  }
}
