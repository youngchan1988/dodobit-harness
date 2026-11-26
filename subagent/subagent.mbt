// The durable subagent-child descriptor and the parent-owned catalog.
//
// Ported from deepseek-harness
// `packages/subagent/subagent/src/descriptor.ts` (269 lines) and
// `src/catalog.ts` (201 lines): the descriptor version at `:48`, the
// one-shot and continuable payloads at `:61-94`, the snapshot at
// `:230-249`, the fold at `:263-269`, the catalog event at `catalog.ts:28-45`,
// the projection at `:77-110`, and `establishCatalogChild` at `:145-167`.
// Catalog payload version 3 and its name/label/mode validation landed in
// 0.2.2-alpha.2 (`ff563d07e0`, `a4c933ad1f`, `4618fddfb5`).
//
// # Deviations from the TS source, all deliberate
//
// **The descriptor is a typed enum; the persisted parse keeps the same
// version gate and unknown-field rejection.** The TS parse over
// `unknown` reduces to a `Json -> Result` decode with the identical
// rejections (chain theme 7).
//
// **The chunked catalog list is a plain array.** `dsh-chunked-list` splits
// one growing catalog across bounded events for the wire; the port's
// projection state is the entry array itself, in event order, with the
// inherited-prefix floor kept.
//
// **The catalog state and view schemas are hand-written decoders.** TS
// builds them from zod (`catalog.ts:62-110`); the port walks the same
// closed key sets, versions, modes, labels, and name grammar by hand. They
// keep the restoration contract — a checkpoint holding an invalid own fact
// rejects — while the `wire.view` stays total, dropping payloads it cannot
// decode (chain theme 7).
//
// **External execution emission is absent.** `establishExternalCatalogChild`
// (`catalog.ts:170-180`) records an out-of-process child without a local
// Session; the port has no external provider, so
// `external_subagent_catalog_version` was retired with it. Historical v2
// facts still fold and present.
//
// **Sibling-name uniqueness among durable facts is not re-checked here.**
// TS's native v4 admission rejects a repeated sibling name in own catalog
// facts (`validation.ts:128`); the port's `session_format/v4_admission.mbt`
// carries that check, so this projection validates each fact's shape only.

///|
/// The durable descriptor event type.
/// Source: `descriptor.ts:38`.
pub let descriptor_event : String = "subagent/descriptor"

///|
/// The catalog event type.
/// Source: `catalog.ts:42`.
pub let catalog_event : String = "subagent/catalog"

///|
/// The descriptor format version, stamped into every appended event and
/// required verbatim by the fold.
/// Source: `descriptor.ts:48`.
pub let subagent_descriptor_version : Int = 3

///|
/// The catalog payload version emitted by local child creation: v3 adds each
/// child's name, unique among its siblings.
/// Source: `catalog.ts:24`.
pub let subagent_catalog_version : Int = 3

///|
/// A session-backed subagent that cannot be cold-resumed after its run.
/// Source: `descriptor.ts:61`.
pub(all) struct OneShotDescriptor {
  /// The initial delegation's short description, the durable creation
  /// label.
  label : String?
} derive(Eq, @debug.Debug)

///|
/// A session-backed subagent whose declared composition supports cold
/// resume.
/// Source: `descriptor.ts:72`.
pub(all) struct ContinuableDescriptor {
  /// The initial delegation's short description.
  label : String
  /// Resolved child provider, when one was declared.
  agent_provider : String?
  /// Resolved child model, when one was declared.
  agent_model : String?
  /// Resolved child reasoning effort, when one was declared.
  agent_reasoning_effort : String?
  /// Per-child persona that shadows the deployment persona on resume.
  persona : String?
  /// Child tool scoping reapplied on resume: allowed names.
  tool_allow : Array[String]?
  /// Child tool scoping reapplied on resume: denied names.
  tool_deny : Array[String]?
} derive(Eq, @debug.Debug)

///|
/// The supported durable subagent identity and optional continuation
/// composition.
/// Source: `descriptor.ts:89`.
pub(all) enum SubagentDescriptorData {
  OneShot(String, OneShotDescriptor)
  Continuable(String, ContinuableDescriptor)
} derive(Eq, @debug.Debug)

///|
/// The descriptor's provider name.
pub fn SubagentDescriptorData::provider(
  self : SubagentDescriptorData,
) -> String {
  match self {
    OneShot(provider, _) => provider
    Continuable(provider, _) => provider
  }
}

///|
/// The descriptor's mode name.
pub fn SubagentDescriptorData::mode(self : SubagentDescriptorData) -> String {
  match self {
    OneShot(_, _) => "one-shot"
    Continuable(_, _) => "continuable"
  }
}

///|
/// The descriptor's label.
pub fn SubagentDescriptorData::label(self : SubagentDescriptorData) -> String? {
  match self {
    OneShot(_, data) => data.label
    Continuable(_, data) => Some(data.label)
  }
}

///|
/// Serialize one descriptor to its durable payload.
/// Source: the shape `snapshotSubagentDescriptor` stamped at `:233-243`.
pub fn descriptor_to_json(data : SubagentDescriptorData) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["version"] = Json::number(subagent_descriptor_version.to_double())
  fields["mode"] = Json::string(data.mode())
  fields["provider"] = Json::string(data.provider())
  match data.label() {
    Some(label) => fields["label"] = Json::string(label)
    None => ()
  }
  match data {
    OneShot(_, _) => ()
    Continuable(_, continuable) => {
      match continuable.agent_provider {
        Some(provider) => fields["agentProvider"] = Json::string(provider)
        None => ()
      }
      match continuable.agent_model {
        Some(model) => fields["agentModel"] = Json::string(model)
        None => ()
      }
      match continuable.agent_reasoning_effort {
        Some(effort) => fields["agentReasoningEffort"] = Json::string(effort)
        None => ()
      }
      match continuable.persona {
        Some(persona) => fields["persona"] = Json::string(persona)
        None => ()
      }
      match continuable.tool_allow {
        Some(allow) =>
          fields["toolFilter"] = Json::object({
            "allow": Json::array(allow.map(fn(n) { Json::string(n) })),
          })
        None => ()
      }
      match continuable.tool_deny {
        Some(deny) =>
          fields["toolFilter"] = Json::object({
            "deny": Json::array(deny.map(fn(n) { Json::string(n) })),
          })
        None => ()
      }
    }
  }
  Json::object(fields)
}

///|
/// Decode one persisted descriptor payload. A current-version payload that
/// does not match its declared schema rejects; another version answers
/// `Ok(None)` — the child cannot be classified by this runtime.
/// Source: `:168-222` `parseSubagentDescriptor` + `:263-269` the fold.
pub fn descriptor_from_json(
  payload : Json,
) -> Result[SubagentDescriptorData?, String] {
  let fields = match payload {
    Object(fields) => fields
    _ => return Err("persisted subagent descriptor payload must be an object")
  }
  let version = match fields.get("version") {
    Some(Number(version, ..)) => version.to_int()
    _ => return Err("persisted subagent descriptor version must be a number")
  }
  if version != subagent_descriptor_version {
    return Ok(None)
  }
  let mode = match fields.get("mode") {
    Some(String(mode)) => mode
    _ =>
      return Err(
        "persisted subagent descriptor mode must be \"one-shot\" or \"continuable\"",
      )
  }
  let provider = match fields.get("provider") {
    Some(String(provider)) => provider
    _ => return Err("persisted subagent descriptor provider must be a string")
  }
  fn optional_string(key : String) -> Result[String?, String] {
    match fields.get(key) {
      None => Ok(None)
      Some(String(value)) => Ok(Some(value))
      Some(_) =>
        Err("persisted subagent descriptor " + key + " must be a string")
    }
  }
  if mode == "one-shot" {
    let label = match optional_string("label") {
      Ok(label) => label
      Err(message) => return Err(message)
    }
    return Ok(Some(OneShot(provider, { label, })))
  }
  if mode == "continuable" {
    let label = match fields.get("label") {
      Some(String(label)) => label
      _ => return Err("persisted subagent descriptor label must be a string")
    }
    let agent_provider = match optional_string("agentProvider") {
      Ok(value) => value
      Err(message) => return Err(message)
    }
    let agent_model = match optional_string("agentModel") {
      Ok(value) => value
      Err(message) => return Err(message)
    }
    let agent_reasoning_effort = match optional_string("agentReasoningEffort") {
      Ok(value) => value
      Err(message) => return Err(message)
    }
    let persona = match optional_string("persona") {
      Ok(value) => value
      Err(message) => return Err(message)
    }
    Ok(
      Some(
        Continuable(provider, {
          label,
          agent_provider,
          agent_model,
          agent_reasoning_effort,
          persona,
          tool_allow: None,
          tool_deny: None,
        }),
      ),
    )
  } else {
    return Err(
      "persisted subagent descriptor mode must be \"one-shot\" or \"continuable\"",
    )
  }
}

///|
/// Fold a child log to its supported descriptor: the FIRST
/// `subagent/descriptor` event is authoritative.
/// Source: `:263-269` `foldSubagentDescriptor`.
pub fn fold_subagent_descriptor(
  events : Array[@session.SessionEvent],
) -> Result[SubagentDescriptorData?, String] {
  for event in events {
    match event.data {
      Extension(name, payload) if name == descriptor_event =>
        return descriptor_from_json(payload)
      _ => ()
    }
  }
  Ok(None)
}

///|
/// One direct child row of the parent's durable catalog.
/// Source: `projection-types.ts` `SubagentCatalogEntry`.
pub(all) struct SubagentCatalogEntry {
  /// The child's session id.
  id : @session.SessionId
  /// The child's creation time.
  created_at : Int64
  /// one-shot, continuable, external, or unknown.
  mode : String
  /// The creation label.
  label : String?
  /// The child's name, unique among its siblings; absent on historical
  /// entries. Source: `projection-types.ts:22-35`.
  name : String?
} derive(Eq, @debug.Debug)

///|
/// The catalog projection key. Source: `catalog.ts:116`.
pub let catalog_projection_key : String = "subagentCatalog"

///|
/// Build the `subagentCatalog` projection: parent-owned direct-child rows
/// in event order, past the inherited fork prefix.
/// Source: `catalog.ts:115-125`.
pub fn subagent_catalog_projection() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    catalog_projection_key,
    catalog_state_schema,
    fn(_header, inherited) {
      Json::object({
        "inherited": Json::number(inherited.value.to_double()),
        "entries": Json::array([]),
      })
    },
    fn(state, event) {
      match event.data {
        Extension(name, payload) if name == catalog_event => {
          let (inherited, payloads) = catalog_state_payloads(state)
          // Entries past the inherited prefix only.
          if event.seq.value < inherited {
            return state
          }
          match catalog_entry_of(payload) {
            Some(_entry) => {
              payloads.push(payload)
              catalog_state_json(inherited, payloads)
            }
            None => state
          }
        }
        _ => state
      }
    },
    wire=@session_projection.ProjectionWire::new(catalog_view_schema, fn(
      state,
    ) {
      let (_, payloads) = catalog_state_payloads(state)
      let entries : Array[Json] = []
      for payload in payloads {
        match catalog_entry_of(payload) {
          Some(entry) => entries.push(catalog_entry_json(entry))
          None => ()
        }
      }
      Json::array(entries)
    }),
    state_version=6,
  )
}

///|
/// Read the folded catalog state's raw event payloads.
fn catalog_state_payloads(state : Json) -> (Int, Array[Json]) {
  match state {
    Object(fields) => {
      let inherited = match fields.get("inherited") {
        Some(Number(value, ..)) => value.to_int()
        _ => 0
      }
      let payloads : Array[Json] = []
      match fields.get("entries") {
        Some(Array(items)) =>
          for item in items {
            payloads.push(item)
          }
        _ => ()
      }
      (inherited, payloads)
    }
    _ => (0, [])
  }
}

///|
/// Serialize the folded catalog state over raw event payloads.
fn catalog_state_json(inherited : Int, payloads : Array[Json]) -> Json {
  Json::object({
    "inherited": Json::number(inherited.to_double()),
    "entries": Json::array(payloads),
  })
}

///|
/// Serialize one catalog entry.
fn catalog_entry_json(entry : SubagentCatalogEntry) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["id"] = Json::string(entry.id.value)
  fields["createdAt"] = Json::number(entry.created_at.to_double())
  fields["mode"] = Json::string(entry.mode)
  match entry.label {
    Some(label) => fields["label"] = Json::string(label)
    None => ()
  }
  match entry.name {
    Some(name) => fields["name"] = Json::string(name)
    None => ()
  }
  Json::object(fields)
}

///|
/// Decode one catalog event payload.
fn catalog_entry_of(payload : Json) -> SubagentCatalogEntry? {
  match payload {
    Object(fields) => {
      let id = match fields.get("childId") {
        Some(String(id)) => @session.session_id(id)
        _ => return None
      }
      let created_at = match fields.get("childCreatedAt") {
        Some(Number(value, ..)) => value.to_int64()
        _ => return None
      }
      let mode = match fields.get("mode") {
        Some(String(mode)) => mode
        _ => return None
      }
      let label = match fields.get("label") {
        Some(String(label)) => Some(label)
        _ => None
      }
      let name = match fields.get("name") {
        Some(String(name)) =>
          if is_agent_name(name) {
            Some(name)
          } else {
            return None
          }
        _ => None
      }
      Some({ id, created_at, mode, label, name, })
    }
    _ => None
  }
}

///|
/// Collect the names recorded in one parent's catalog.
/// Source: `catalog.ts:196-205` `catalogNames` (a `Set` becomes a key map).
fn catalog_names(entries : Array[SubagentCatalogEntry]) -> Map[String, Bool] {
  let names : Map[String, Bool] = Map([])
  for entry in entries {
    match entry.name {
      Some(name) => names[name] = true
      None => ()
    }
  }
  names
}

///|
/// Append a complete direct-child discovery fact to its parent session.
/// Source: `catalog.ts:152-167` `establishCatalogChild`.
pub fn establish_catalog_child(
  parent : @session.Session,
  child : @session.SessionHeader,
  mode~ : String,
  label~ : String,
  name~ : String,
) -> Unit raise @session.SessionError {
  let _ = parent.append(
    @session.Extension(
      catalog_event,
      Json::object({
        "version": Json::number(subagent_catalog_version.to_double()),
        "childId": Json::string(child.id.value),
        "childCreatedAt": Json::number(child.created_at.to_double()),
        "mode": Json::string(mode),
        "label": Json::string(label),
        "name": Json::string(name),
      }),
    ),
  )
}

///|
/// Validate the folded catalog state: the inherited floor, plus every own fact
/// against its version's closed schema. Source: `catalog.ts:62-110` the zod
/// `stateSchema`, which rejects a checkpoint carrying an invalid own fact.
fn catalog_state_schema(state : Json) -> Result[Unit, String] {
  let fields = match state {
    Object(fields) => fields
    _ => return Err("catalog state must be an object")
  }
  match fields.get("inherited") {
    Some(value) =>
      match catalog_nonnegative_integer(value, "catalog state inherited") {
        Ok(_) => ()
        Err(message) => return Err(message)
      }
    None => return Err("catalog state inherited must be a number")
  }
  match fields.get("entries") {
    Some(Array(payloads)) =>
      for payload in payloads {
        match catalog_payload_error(payload) {
          Ok(_) => ()
          Err(message) => return Err(message)
        }
      }
    Some(_) => return Err("catalog state entries must be an array")
    None => return Err("catalog state entries must be an array")
  }
  Ok(())
}

///|
/// Validate the emitted catalog view: one row per own fact.
/// Source: `catalog.ts:84-108` the zod `viewSchema`.
fn catalog_view_schema(view : Json) -> Result[Unit, String] {
  match view {
    Array(entries) =>
      for entry in entries {
        match catalog_entry_error(entry) {
          Ok(_) => ()
          Err(message) => return Err(message)
        }
      }
    _ => return Err("catalog view must be an array")
  }
  Ok(())
}

///|
/// Validate one catalog event payload. Source: `catalog.ts:62-95`.
fn catalog_payload_error(payload : Json) -> Result[Unit, String] {
  let fields = match payload {
    Object(fields) => fields
    _ => return Err("catalog fact must be an object")
  }
  let version = match fields.get("version") {
    Some(value) =>
      match catalog_nonnegative_integer(value, "catalog fact version") {
        Ok(version) => version
        Err(message) => return Err(message)
      }
    None => return Err("catalog fact version must be a number")
  }
  match fields.get("childId") {
    Some(String(_)) => ()
    _ => return Err("catalog fact childId must be a string")
  }
  match fields.get("childCreatedAt") {
    Some(value) =>
      match catalog_nonnegative_integer(value, "catalog fact childCreatedAt") {
        Ok(_) => ()
        Err(message) => return Err(message)
      }
    None => return Err("catalog fact childCreatedAt must be a number")
  }
  let mode = match fields.get("mode") {
    Some(String(mode)) => mode
    _ => return Err("catalog fact mode must be a string")
  }
  let mode_ok = match version {
    0 => mode == "one-shot" || mode == "continuable"
    1 => mode == "one-shot" || mode == "continuable" || mode == "unknown"
    2 => mode == "external"
    3 => mode == "continuable" || mode == "external"
    _ =>
      return Err(
        "catalog fact version " + version.to_string() + " is unsupported",
      )
  }
  if !mode_ok {
    return Err(
      "catalog fact mode \"" +
      mode +
      "\" is not supported at version " +
      version.to_string(),
    )
  }
  match fields.get("label") {
    Some(String(_)) => ()
    Some(_) => return Err("catalog fact label must be a string")
    None =>
      if mode == "continuable" {
        return Err("catalog fact label must be a string")
      }
  }
  let allowed = ["version", "childId", "childCreatedAt", "mode", "label"]
  if version == 3 {
    allowed.push("name")
    let name = match fields.get("name") {
      Some(String(name)) => name
      _ => return Err("catalog fact name must be a string")
    }
    if !is_agent_name(name) {
      return Err("catalog fact name is not a valid agent name")
    }
  }
  for key in fields.keys() {
    if !allowed.contains(key) {
      return Err("catalog fact field \"" + key + "\" is not allowed")
    }
  }
  Ok(())
}

///|
/// Validate one emitted catalog view row. Source: `catalog.ts:84-108`.
fn catalog_entry_error(entry : Json) -> Result[Unit, String] {
  let fields = match entry {
    Object(fields) => fields
    _ => return Err("catalog entry must be an object")
  }
  match fields.get("id") {
    Some(String(_)) => ()
    _ => return Err("catalog entry id must be a string")
  }
  match fields.get("createdAt") {
    Some(value) =>
      match catalog_nonnegative_integer(value, "catalog entry createdAt") {
        Ok(_) => ()
        Err(message) => return Err(message)
      }
    None => return Err("catalog entry createdAt must be a number")
  }
  let mode = match fields.get("mode") {
    Some(String(mode)) => mode
    _ => return Err("catalog entry mode must be a string")
  }
  if mode != "one-shot" &&
    mode != "continuable" &&
    mode != "external" &&
    mode != "unknown" {
    return Err("catalog entry mode \"" + mode + "\" is unsupported")
  }
  match fields.get("label") {
    Some(String(_)) => ()
    Some(_) => return Err("catalog entry label must be a string")
    None =>
      if mode == "continuable" {
        return Err("catalog entry label must be a string")
      }
  }
  let allowed = ["id", "createdAt", "mode", "label"]
  if mode == "continuable" || mode == "external" {
    allowed.push("name")
    match fields.get("name") {
      Some(String(name)) =>
        if !is_agent_name(name) {
          return Err("catalog entry name is not a valid agent name")
        }
      Some(_) => return Err("catalog entry name must be a string")
      None => ()
    }
  }
  for key in fields.keys() {
    if !allowed.contains(key) {
      return Err("catalog entry field \"" + key + "\" is not allowed")
    }
  }
  Ok(())
}

///|
/// Read a non-negative integral JSON number.
fn catalog_nonnegative_integer(
  value : Json,
  subject : String,
) -> Result[Int, String] {
  match value {
    Number(number, ..) =>
      if number < 0.0 || number != number.floor() {
        Err(subject + " must be a non-negative integer")
      } else {
        Ok(number.to_int())
      }
    _ => Err(subject + " must be a number")
  }
}
