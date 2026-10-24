// Catalog facts: historical child evidence, descriptor interpretation, and the
// versioned catalog-fact view the v3 -> v4 migration completes its catalog
// from.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/facts.ts` (93 lines).
//
// Deviations from the TS source, all deliberate:
// - Catalog facts stay `Map[String, Json]` records rather than structs: they
//   are echoed into the emitted `subagent/catalog` payload verbatim, including
//   extension members the port does not interpret.

// ---------------------------------------------------------------------------
// Catalog facts

///|
/// Validate the historical fields used for catalog membership without
/// interpreting extensions.
/// Source: `facts.ts:65` `catalogFact`.
pub fn catalog_fact(
  value : Json,
  subject? : String,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(catalog_fact_raise(value, subject)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `catalog_fact`.
fn catalog_fact_raise(
  value : Json,
  subject : String?,
) -> Map[String, Json] raise SessionFormatError {
  let label = match subject {
    Some(subject) => subject
    None => "subagent/catalog"
  }
  let fact = match json_object_or_none(value) {
    Some(fact) => fact
    None =>
      raise Invalid(label + " requires a supported versioned catalog fact")
  }
  let version = json_number_or_none(fact.get("version").unwrap_or(Json::null()))
  let mode = record_string(fact, "mode")
  let supported_version = version == Some(0.0) ||
    version == Some(1.0) ||
    version == Some(2.0)
  let supported_mode = ["continuable", "one-shot", "external", "unknown"].contains(
    mode,
  )
  let version_is_two = version == Some(2.0)
  let has_string_label = match fact.get("label") {
    Some(String(_)) => true
    _ => false
  }
  let label_is_string = match fact.get("label") {
    None => true
    Some(String(_)) => true
    Some(_) => false
  }
  let child_id_is_string = match fact.get("childId") {
    Some(String(_)) => true
    _ => false
  }
  let supported = supported_version &&
    supported_mode &&
    child_id_is_string &&
    version_is_two == (mode == "external") &&
    !(version == Some(0.0) && mode == "unknown") &&
    (mode != "continuable" || has_string_label) &&
    label_is_string
  if !supported {
    raise Invalid(label + " requires a supported versioned catalog fact")
  }
  let _ = session_format_count(
    fact.get("childCreatedAt").unwrap_or(Json::null()),
    "catalog child creation time",
  )
  fact
}

///|
/// Validate supplemental child evidence supplied across the migration JSON
/// interface. Source: `facts.ts:43` `childCatalogSource`.
pub fn child_catalog_source(
  value : Json,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(child_catalog_source_raise(value)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `child_catalog_source`.
fn child_catalog_source_raise(
  value : Json,
) -> Map[String, Json] raise SessionFormatError {
  let source = match json_object_or_none(value) {
    Some(source) => source
    None =>
      raise Unsupported(
        "catalog migration requires historical child identity and descriptor evidence",
      )
  }
  let has_child_id = match source.get("childId") {
    Some(String(_)) => true
    _ => false
  }
  if !has_child_id || !source.contains("descriptor") {
    raise Unsupported(
      "catalog migration requires historical child identity and descriptor evidence",
    )
  }
  let _ = session_format_count(
    source.get("childCreatedAt").unwrap_or(Json::null()),
    "catalog child creation time",
  )
  let _ = session_format_count(
    source.get("descriptorCount").unwrap_or(Json::null()),
    "child descriptor count",
  )
  source
}

///|
/// Name the child and its optional storage-owned location in a diagnostic.
/// Source: `facts.ts:88` `childCatalogSubject`.
pub fn child_catalog_subject(source : Map[String, Json]) -> String {
  let id = record_string(source, "childId")
  match source.get("sourcePath") {
    Some(String(path)) => "Session " + id + " (raw log: " + path + ")"
    _ => "Session " + id
  }
}

///|
/// Interpret only the discovery fields of known historical descriptors.
/// Source: `facts.ts:57` `childCatalogFact`.
///
/// Returns `None` when the evidence carries no exactly-one supported own
/// descriptor, which is the "membership without a usable descriptor" case the
/// catalog backfills as `unknown`.
pub fn child_catalog_fact(
  source : Map[String, Json],
) -> Result[Map[String, Json]?, SessionFormatError] {
  Ok(child_catalog_fact_raise(source)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `child_catalog_fact`.
fn child_catalog_fact_raise(
  source : Map[String, Json],
) -> Map[String, Json]? raise SessionFormatError {
  let id = record_string(source, "childId")
  let descriptor = source.get("descriptor").unwrap_or(Json::null())
  let count = json_number_or_none(
    source.get("descriptorCount").unwrap_or(Json::null()),
  )
  if count != Some(1.0) {
    return None
  }
  let record = match json_object_or_none(descriptor) {
    Some(record) => record
    None => return None
  }
  let descriptor_version = json_number_or_none(
    record.get("version").unwrap_or(Json::null()),
  )
  let known = descriptor_version == Some(1.0) ||
    descriptor_version == Some(2.0) ||
    descriptor_version == Some(3.0)
  if !known {
    return None
  }
  let subject = child_catalog_subject(source)
  match record.get("provider") {
    Some(String(_)) => ()
    _ =>
      raise Unsupported(
        subject + " has an invalid subagent descriptor provider",
      )
  }
  let mode = record_string(record, "mode")
  if descriptor_version != Some(1.0) &&
    mode != "continuable" &&
    mode != "one-shot" {
    raise Unsupported(subject + " has an invalid subagent descriptor mode")
  }
  let fact : Map[String, Json] = {
    "version": json_int(0),
    "childId": Json::string(id),
    "childCreatedAt": source.get("childCreatedAt").unwrap_or(Json::null()),
    "mode": Json::string(
      if descriptor_version == Some(1.0) {
        "continuable"
      } else {
        mode
      },
    ),
  }
  if record.contains("label") {
    fact["label"] = record.get("label").unwrap_or(Json::null())
  }
  Some(catalog_fact_raise(Json::object(fact), Some(subject)))
}

///|
/// Collect a child's own descriptor without requiring one before its parent
/// catalog is read. Source: `facts.ts:12` `historicalChildCatalogSource`.
pub fn historical_child_catalog_source(
  artifact : SessionFormatArtifact,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(historical_child_catalog_source_raise(artifact)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `historical_child_catalog_source`.
fn historical_child_catalog_source_raise(
  artifact : SessionFormatArtifact,
) -> Map[String, Json] raise SessionFormatError {
  let header = artifact.header
  if header.origin != Some("subagent") || header.parent_session is None {
    raise Unsupported(
      "catalog migration requires a subagent child with a direct parent",
    )
  }
  let descriptors : Array[Json] = []
  for event in artifact.events {
    if event.type_ == "subagent/descriptor" &&
      event.seq >= artifact.inherited_event_count {
      descriptors.push(event.data)
    }
  }
  let descriptor = if descriptors.length() > 0 {
    descriptors[0]
  } else {
    Json::null()
  }
  let source : Map[String, Json] = {
    "childId": Json::string(header.id),
    "childCreatedAt": json_int(header.created_at),
    "descriptorCount": json_int(descriptors.length()),
    "descriptor": descriptor,
  }
  let _ = child_catalog_fact_raise(source)
  source
}
