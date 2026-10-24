// Blackbox tests for historical child catalog completion. Behavior cases
// mirror `packages/session/session-format-v3-to-v4/tests/catalog-completion.spec.ts`
// (179 lines).
//
// Deviation from the spec: `sessionFormatV3ToV4.createStage` (the declaration
// without evidence) does not exist in the port, because a stage that cannot see
// its children must refuse to run and nothing needs one. The "requires explicit
// historical child facts" case is therefore a matter of the API shape here:
// `create_session_format_v3_to_v4` takes the evidence as a parameter.

///|
/// The canonical child catalog fact.
fn catalog_child() -> Json {
  json_of([
    ("version", Json::number(0.0)),
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(2.0)),
    ("mode", Json::string("continuable")),
    ("label", Json::string("child task")),
  ])
}

///|
/// Wrap one catalog fact as the child evidence a parent migration receives.
/// Source: the wrapper in `catalog-completion.spec.ts:9`.
fn catalog_evidence(
  value : Json,
) -> Result[Json, @session_format.SessionFormatError] {
  match @session_format.catalog_fact(value) {
    Err(error) => Err(error)
    Ok(fact) => {
      let descriptor : Map[String, Json] = {
        "version": Json::number(3.0),
        "provider": Json::string("spawn"),
        "mode": fact.get("mode").unwrap_or(Json::string("unknown")),
      }
      if fact.contains("label") {
        descriptor["label"] = fact.get("label").unwrap_or(Json::null())
      }
      Ok(
        json_of([
          ("childId", fact.get("childId").unwrap_or(Json::null())),
          ("childCreatedAt", fact.get("childCreatedAt").unwrap_or(Json::null())),
          ("descriptorCount", Json::number(1.0)),
          ("descriptor", Json::object(descriptor)),
        ]),
      )
    }
  }
}

///|
/// The child evidence of one catalog fact.
fn catalog_evidence_of(value : Json) -> Json {
  expect_ok(catalog_evidence(value))
}

///|
/// Migrate one event list with the supplied evidence.
fn catalog_migrate(
  events : Array[@session_format.SessionFormatEvent],
  children : Array[Json],
  seeded : Bool,
  inherited_event_count : Int,
) -> Result[
  @session_format.SessionFormatArtifact,
  @session_format.SessionFormatError,
] {
  let header = migration_header(
    seeded,
    if seeded {
      Some("ancestor")
    } else {
      None
    },
  )
  @session_format.migrate_v3_artifact_to_v4(
    migration_artifact(header, events, inherited_event_count),
    children,
  )
}

///|
/// The catalog event emitted for one fact at one position.
fn catalog_event(
  seq : Int,
  time : Int,
  data : Json,
) -> @session_format.SessionFormatEvent {
  migration_event("subagent/catalog", seq, time, data)
}

///|
test "interprets V1 descriptors and includes an evidence source path in diagnostics (catalog-completion.spec.ts:18)" {
  let fact = expect_ok(
    @session_format.child_catalog_fact(
      map_of([
        ("childId", Json::string("child")),
        ("childCreatedAt", Json::number(2.0)),
        ("descriptorCount", Json::number(1.0)),
        (
          "descriptor",
          json_of([
            ("version", Json::number(1.0)),
            ("provider", Json::string("spawn")),
            ("label", Json::string("legacy child")),
          ]),
        ),
      ]),
    ),
  )
  match fact {
    Some(fact) => {
      assert_eq(fact.get("version"), Some(Json::number(0.0)))
      assert_eq(fact.get("mode"), Some(Json::string("continuable")))
      assert_eq(fact.get("label"), Some(Json::string("legacy child")))
    }
    None => abort("expected an interpreted descriptor")
  }
  assert_eq(
    @session_format.child_catalog_subject(
      map_of([
        ("childId", Json::string("child")),
        ("sourcePath", Json::string("/tmp/session.v3.jsonl")),
      ]),
    ),
    "Session child (raw log: /tmp/session.v3.jsonl)",
  )
}

///|
test "appends deterministic child facts without changing source events (catalog-completion.spec.ts:27)" {
  let source = [
    migration_event(
      "feedback/record",
      0,
      10,
      Json::object({ "text": Json::string("retained") }),
    ),
  ]
  let artifact = expect_ok(
    catalog_migrate(source, [catalog_evidence_of(catalog_child())], false, 0),
  )
  assert_eq(artifact.events[0], source[0])
  assert_eq(artifact.events[1], catalog_event(1, 10, catalog_child()))
  let repeated = expect_ok(
    catalog_migrate(source, [catalog_evidence_of(catalog_child())], false, 0),
  )
  assert_eq(repeated.events, artifact.events)
  assert_eq(source.length(), 1)
}

///|
test "preserves existing facts and adds only missing children (catalog-completion.spec.ts:36)" {
  let source = [catalog_event(0, 5, catalog_child())]
  let duplicated = expect_ok(
    catalog_migrate(
      source,
      [
        catalog_evidence_of(catalog_child()),
        catalog_evidence_of(catalog_child()),
      ],
      false,
      0,
    ),
  )
  assert_eq(duplicated.events, source)
  let second = json_of([
    ("version", Json::number(0.0)),
    ("childId", Json::string("second")),
    ("childCreatedAt", Json::number(2.0)),
    ("mode", Json::string("continuable")),
    ("label", Json::string("child task")),
  ])
  let extended = expect_ok(
    catalog_migrate(
      source,
      [catalog_evidence_of(catalog_child()), catalog_evidence_of(second)],
      false,
      0,
    ),
  )
  assert_eq(extended.events.length(), 2)
}

///|
test "does not treat inherited catalog membership as owned (catalog-completion.spec.ts:43)" {
  let source = [
    catalog_event(0, 1, catalog_child()),
    migration_event(
      "session/end-seed",
      1,
      2,
      json_of([("inherited", Json::boolean(true))]),
    ),
  ]
  let artifact = expect_ok(
    catalog_migrate(source, [catalog_evidence_of(catalog_child())], true, 1),
  )
  assert_eq(artifact.inherited_event_count, 1)
  assert_eq(artifact.events[2], catalog_event(2, 2, catalog_child()))
}

///|
test "validates catalog payloads only after the final inherited seed marker (catalog-completion.spec.ts:53)" {
  let uninterpreted = catalog_event(
    0,
    1,
    json_of([("version", Json::number(99.0))]),
  )
  let seed = fn(seq, time) {
    migration_event(
      "session/end-seed",
      seq,
      time,
      json_of([("inherited", Json::boolean(true))]),
    )
  }
  let source = [
    uninterpreted,
    seed(1, 2),
    { ..uninterpreted, seq: 2, },
    seed(3, 2),
  ]
  let artifact = expect_ok(
    catalog_migrate(source, [catalog_evidence_of(catalog_child())], true, 3),
  )
  assert_eq(artifact.events.length(), 5)
  assert_eq(artifact.events[4], catalog_event(4, 2, catalog_child()))
  let trailing : Array[@session_format.SessionFormatEvent] = source.copy()
  trailing.push({ ..uninterpreted, seq: 4, })
  expect_error(catalog_migrate(trailing, [], true, 3), "supported versioned")
  expect_error(
    catalog_migrate([uninterpreted], [], false, 0),
    "supported versioned",
  )
}

///|
test "refuses conflicting identities and invalid evidence modes (catalog-completion.spec.ts:63)" {
  // The evidence wrapper validates the catalog fact before it builds a
  // descriptor, so an unsupported mode is refused there (`catalog-completion.spec.ts:66`).
  expect_error(
    catalog_evidence(
      json_of([
        ("version", Json::number(0.0)),
        ("childId", Json::string("child")),
        ("childCreatedAt", Json::number(2.0)),
        ("mode", Json::string("invalid")),
      ]),
    ),
    "supported versioned",
  )
  let unsupported_mode = json_of([
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(2.0)),
    ("descriptorCount", Json::number(1.0)),
    (
      "descriptor",
      json_of([
        ("version", Json::number(3.0)),
        ("provider", Json::string("spawn")),
        ("mode", Json::string("invalid")),
      ]),
    ),
  ])
  expect_error(
    catalog_migrate([], [unsupported_mode], false, 0),
    "invalid subagent descriptor mode",
  )
  let conflicting = json_of([
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(3.0)),
    ("descriptorCount", Json::number(1.0)),
    (
      "descriptor",
      json_of([
        ("version", Json::number(3.0)),
        ("provider", Json::string("spawn")),
        ("mode", Json::string("continuable")),
        ("label", Json::string("child task")),
      ]),
    ),
  ])
  expect_error(
    catalog_migrate(
      [catalog_event(0, 2, catalog_child())],
      [conflicting],
      false,
      0,
    ),
    "conflicts",
  )
}

///|
test "extracts the own descriptor after a fork prefix (catalog-completion.spec.ts:69)" {
  let header : @session_format.SessionFormatHeader = {
    ..migration_header(true, Some("parent")),
    id: "child",
    created_at: 2,
    origin: Some("subagent"),
  }
  let descriptor = fn(seq, mode) {
    migration_event(
      "subagent/descriptor",
      seq,
      seq + 1,
      json_of([
        ("version", Json::number(3.0)),
        ("mode", Json::string(mode)),
        ("provider", Json::string("fork")),
        ("label", Json::string("child task")),
      ]),
    )
  }
  let artifact = migration_artifact(
    header,
    [descriptor(0, "one-shot"), descriptor(1, "continuable")],
    1,
  )
  let source = expect_ok(
    @session_format.historical_child_catalog_source(artifact),
  )
  let fact = expect_ok(@session_format.child_catalog_fact(source))
  assert_eq(
    fact,
    Some({
      "version": Json::number(0.0),
      "childId": Json::string("child"),
      "childCreatedAt": Json::number(2.0),
      "mode": Json::string("continuable"),
      "label": Json::string("child task"),
    }),
  )
  let prefixed = expect_ok(
    @session_format.historical_child_catalog_source({
      ..artifact,
      inherited_event_count: 0,
    }),
  )
  let fallback = expect_ok(
    catalog_migrate([], [Json::object(prefixed)], false, 0),
  )
  assert_eq(fallback.events.length(), 1)
  match fallback.events[0].data {
    Object(data) => {
      assert_eq(data.get("version"), Some(Json::number(1.0)))
      assert_eq(data.get("mode"), Some(Json::string("unknown")))
    }
    _ => abort("expected a catalog payload")
  }
  let empty = expect_ok(
    @session_format.historical_child_catalog_source({ ..artifact, events: [], }),
  )
  let empty_run = expect_ok(
    catalog_migrate([], [Json::object(empty)], false, 0),
  )
  assert_eq(empty_run.events.length(), 1)
}

///|
test "orders tied and differently dated children independently of enumeration (catalog-completion.spec.ts:85)" {
  // The direct evidence validator accepts the same record the migration reads.
  assert_eq(
    expect_ok(
      @session_format.child_catalog_source(catalog_evidence_of(catalog_child())),
    ),
    match catalog_evidence_of(catalog_child()) {
      Object(entries) => entries
      _ => abort("expected an object")
    },
  )
  let with_id = fn(id, created_at) {
    json_of([
      ("version", Json::number(0.0)),
      ("childId", Json::string(id)),
      ("childCreatedAt", Json::number(created_at)),
      ("mode", Json::string("continuable")),
      ("label", Json::string("child task")),
    ])
  }
  let artifact = expect_ok(
    catalog_migrate(
      [],
      [
        catalog_evidence_of(with_id("z", 2.0)),
        catalog_evidence_of(with_id("a", 2.0)),
        catalog_evidence_of(with_id("first", 1.0)),
        catalog_evidence_of(with_id("child", 3.0)),
        catalog_evidence_of(with_id("ch", 3.0)),
      ],
      false,
      0,
    ),
  )
  let ids = artifact.events.map(fn(event) {
    match event.data {
      Object(data) => data.get("childId").unwrap_or(Json::null())
      _ => Json::null()
    }
  })
  assert_eq(ids, [
    Json::string("first"),
    Json::string("a"),
    Json::string("z"),
    Json::string("ch"),
    Json::string("child"),
  ])
  assert_eq(artifact.events[0].time, 1)
}

///|
test "rejects duplicates, sparse events, and missing or inconsistent seed cuts (catalog-completion.spec.ts:91)" {
  let catalog = catalog_event(0, 1, catalog_child())
  expect_error(
    catalog_migrate([catalog, { ..catalog, seq: 1, }], [], false, 0),
    "duplicate",
  )
  expect_error(catalog_migrate([{ ..catalog, seq: 1, }], [], false, 0), "dense")
  expect_error(
    migration_feed(
      migration_stage(migration_header(true, Some("ancestor")), []),
      [],
    ),
    "inherited event count",
  )
  expect_error(catalog_migrate([], [], false, 1), "disagrees")
}

///|
test "refuses target delivery activation and invalid current ownership (catalog-completion.spec.ts:100)" {
  let delivery = fn(version, session_id) {
    migration_event(
      "session-log-deepseek/delivery-accepted",
      1,
      1,
      json_of([
        ("sessionId", Json::string(session_id)),
        ("throughSeq", Json::number(0.0)),
        ("sessionFormatVersion", Json::number(version)),
      ]),
    )
  }
  let preceding = [
    migration_event(
      "feedback/record",
      0,
      1,
      Json::object({ "text": Json::string("prior") }),
    ),
  ]
  let target : Array[@session_format.SessionFormatEvent] = preceding.copy()
  target.push(delivery(4.0, "other"))
  expect_error(catalog_migrate(target, [], false, 0), "claims target format v4")
  let foreign : Array[@session_format.SessionFormatEvent] = preceding.copy()
  foreign.push(delivery(3.0, "other"))
  expect_error(catalog_migrate(foreign, [], false, 0), "wrong Session")
}

///|
test "retains unknown children while validating available descriptor fields (catalog-completion.spec.ts:108)" {
  let header : @session_format.SessionFormatHeader = {
    ..migration_header(false, Some("parent")),
    origin: None,
  }
  let artifact = migration_artifact(header, [], 0)
  expect_error(
    @session_format.historical_child_catalog_source(artifact),
    "direct parent",
  )
  let subagent : @session_format.SessionFormatHeader = {
    ..header,
    origin: Some("subagent"),
  }
  for
    descriptor in [
      Json::null(),
      Json::object({}),
      json_of([
        ("version", Json::number(4.0)),
        ("mode", Json::string("one-shot")),
        ("provider", Json::string("spawn")),
      ]),
    ] {
    let source = expect_ok(
      @session_format.historical_child_catalog_source({
        header: subagent,
        inherited_event_count: 0,
        events: [migration_event("subagent/descriptor", 0, 1, descriptor)],
      }),
    )
    let migrated = expect_ok(
      catalog_migrate([], [Json::object(source)], false, 0),
    )
    assert_eq(migrated.events.length(), 1)
    match migrated.events[0].data {
      Object(data) => assert_eq(data.get("mode"), Some(Json::string("unknown")))
      _ => abort("expected a catalog payload")
    }
  }
  for
    value in [
      Json::null(),
      json_of([
        ("version", Json::number(2.0)),
        ("childId", Json::string("child")),
        ("childCreatedAt", Json::number(2.0)),
        ("mode", Json::string("continuable")),
        ("label", Json::string("child task")),
      ]),
      json_of([
        ("version", Json::number(0.0)),
        ("childId", Json::null()),
        ("childCreatedAt", Json::number(2.0)),
        ("mode", Json::string("continuable")),
        ("label", Json::string("child task")),
      ]),
      json_of([
        ("version", Json::number(0.0)),
        ("childId", Json::string("child")),
        ("childCreatedAt", Json::number(2.0)),
        ("mode", Json::string("continuable")),
        ("label", Json::null()),
      ]),
      json_of([
        ("version", Json::number(0.0)),
        ("childId", Json::string("child")),
        ("childCreatedAt", Json::number(-1.0)),
        ("mode", Json::string("continuable")),
        ("label", Json::string("child task")),
      ]),
    ] {
    match catalog_evidence(value) {
      Ok(_) => abort("expected invalid catalog evidence")
      Err(_) => ()
    }
  }
  let one_shot = json_of([
    ("version", Json::number(0.0)),
    ("childId", Json::string("one-shot")),
    ("childCreatedAt", Json::number(2.0)),
    ("mode", Json::string("one-shot")),
  ])
  let migrated = expect_ok(
    catalog_migrate([], [catalog_evidence_of(one_shot)], false, 0),
  )
  assert_eq(migrated.events.length(), 1)
}

///|
test "retains existing catalog extensions without interpreting unavailable descriptors (catalog-completion.spec.ts:129)" {
  let data = json_of([
    ("version", Json::number(0.0)),
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(2.0)),
    ("mode", Json::string("continuable")),
    ("label", Json::string("child task")),
    ("plugin", Json::string("retained")),
  ])
  let source = [catalog_event(0, 1, data)]
  for descriptor in [Json::null(), json_of([("version", Json::number(99.0))])] {
    let evidence = json_of([
      ("childId", Json::string("child")),
      ("childCreatedAt", Json::number(2.0)),
      (
        "descriptorCount",
        Json::number(if descriptor == Json::null() { 0.0 } else { 1.0 }),
      ),
      ("descriptor", descriptor),
    ])
    let artifact = expect_ok(catalog_migrate(source, [evidence], false, 0))
    assert_eq(artifact.events, source)
  }
}

///|
test "keeps parent facts authoritative with multiple own descriptors (catalog-completion.spec.ts:137)" {
  let data = json_of([
    ("version", Json::number(0.0)),
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(2.0)),
    ("mode", Json::string("continuable")),
    ("label", Json::string("child task")),
    ("extension", Json::object({ "retained": Json::boolean(true) })),
  ])
  let source = [catalog_event(0, 1, data)]
  let evidence = fn(created_at) {
    json_of([
      ("childId", Json::string("child")),
      ("childCreatedAt", Json::number(created_at)),
      ("descriptorCount", Json::number(2.0)),
      (
        "descriptor",
        json_of([
          ("version", Json::number(3.0)),
          ("mode", Json::string("one-shot")),
          ("provider", Json::string("spawn")),
          ("label", Json::string("ambiguous child identity")),
        ]),
      ),
    ])
  }
  let artifact = expect_ok(catalog_migrate(source, [evidence(2.0)], false, 0))
  assert_eq(artifact.events, source)
  expect_error(catalog_migrate(source, [evidence(3.0)], false, 0), "conflicts")
}

///|
test "continues catalog backfill after unavailable child evidence (catalog-completion.spec.ts:147)" {
  let unavailable = fn(kind) {
    let descriptor = if kind == "missing" {
      Json::null()
    } else if kind == "unknown" {
      json_of([("version", Json::number(99.0))])
    } else {
      json_of([
        ("version", Json::number(3.0)),
        ("mode", Json::string("one-shot")),
        ("provider", Json::string("spawn")),
      ])
    }
    let count = if kind == "missing" {
      0.0
    } else if kind == "multiple" {
      2.0
    } else {
      1.0
    }
    json_of([
      ("childId", Json::string("unavailable")),
      ("childCreatedAt", Json::number(1.0)),
      ("descriptorCount", Json::number(count)),
      ("descriptor", descriptor),
    ])
  }
  for kind in ["missing", "unknown", "multiple"] {
    let artifact = expect_ok(
      catalog_migrate(
        [],
        [catalog_evidence_of(catalog_child()), unavailable(kind)],
        false,
        0,
      ),
    )
    assert_eq(artifact.events, [
      catalog_event(
        0,
        1,
        json_of([
          ("version", Json::number(1.0)),
          ("childId", Json::string("unavailable")),
          ("childCreatedAt", Json::number(1.0)),
          ("mode", Json::string("unknown")),
        ]),
      ),
      catalog_event(1, 1, catalog_child()),
    ])
  }
}

///|
test "refuses malformed supplemental evidence and known descriptor conflicts (catalog-completion.spec.ts:158)" {
  for malformed in [Json::null(), Json::object({})] {
    expect_error(
      catalog_migrate([], [malformed], false, 0),
      "catalog migration requires historical child identity",
    )
  }
  expect_error(
    catalog_migrate(
      [],
      [
        json_of([
          ("childId", Json::string("child")),
          ("childCreatedAt", Json::number(2.0)),
          ("descriptor", Json::null()),
          ("descriptorCount", Json::number(-1.0)),
        ]),
      ],
      false,
      0,
    ),
    "child descriptor count",
  )
  let no_provider = json_of([
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(2.0)),
    ("descriptorCount", Json::number(1.0)),
    (
      "descriptor",
      json_of([
        ("version", Json::number(3.0)),
        ("mode", Json::string("continuable")),
        ("label", Json::string("child task")),
      ]),
    ),
  ])
  expect_error(
    catalog_migrate([], [no_provider], false, 0),
    "invalid subagent descriptor provider",
  )
  let conflicting = json_of([
    ("childId", Json::string("child")),
    ("childCreatedAt", Json::number(2.0)),
    ("descriptorCount", Json::number(1.0)),
    (
      "descriptor",
      json_of([
        ("version", Json::number(3.0)),
        ("provider", Json::string("spawn")),
        ("mode", Json::string("continuable")),
        ("label", Json::string("different")),
      ]),
    ),
  ])
  expect_error(
    catalog_migrate(
      [catalog_event(0, 1, catalog_child())],
      [conflicting],
      false,
      0,
    ),
    "conflicts",
  )
}

///|
test "validates predecessor delivery before preserving its generation identity (catalog-completion.spec.ts:167)" {
  let prior = migration_event(
    "feedback/record",
    0,
    1,
    Json::object({ "text": Json::string("prior") }),
  )
  let marker = fn(seq, session_id, version) {
    migration_event(
      "session-log-deepseek/delivery-accepted",
      seq,
      1,
      json_of([
        ("sessionId", Json::string(session_id)),
        ("throughSeq", Json::number(0.0)),
        ("sessionFormatVersion", Json::number(version)),
      ]),
    )
  }
  let seed = fn(seq) {
    migration_event(
      "session/end-seed",
      seq,
      2,
      json_of([("inherited", Json::boolean(true))]),
    )
  }
  let inherited = expect_ok(
    catalog_migrate([prior, marker(1, "ancestor", 3.0), seed(2)], [], true, 2),
  )
  assert_eq(inherited.events, [prior, marker(1, "ancestor", 3.0), seed(2)])
  expect_error(
    catalog_migrate([prior, seed(1), marker(2, "ancestor", 3.0)], [], true, 1),
    "wrong Session",
  )
  let historical = expect_ok(
    catalog_migrate([prior, marker(1, "ancestor", 2.0)], [], false, 0),
  )
  assert_eq(historical.events.length(), 2)
  // An active marker naming this Session is retained, not treated as foreign.
  let same_parent = expect_ok(
    catalog_migrate([prior, marker(1, "identity", 3.0)], [], false, 0),
  )
  assert_eq(same_parent.events.length(), 2)
  let header : @session_format.SessionFormatHeader = {
    ..migration_header(false, Some("ancestor")),
    id: "parent",
    origin: Some("subagent"),
  }
  let source = expect_ok(
    @session_format.historical_child_catalog_source({
      header,
      inherited_event_count: 0,
      events: [
        migration_event(
          "subagent/descriptor",
          0,
          1,
          json_of([
            ("version", Json::number(3.0)),
            ("mode", Json::string("one-shot")),
            ("provider", Json::string("spawn")),
          ]),
        ),
      ],
    }),
  )
  assert_eq(
    expect_ok(@session_format.child_catalog_fact(source)),
    Some({
      "version": Json::number(0.0),
      "childId": Json::string("parent"),
      "childCreatedAt": Json::number(1.0),
      "mode": Json::string("one-shot"),
    }),
  )
}
