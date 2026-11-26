// Blackbox tests for the batched `Session::append_batch` entry point.
// Behavior cases mirror `packages/core/session/tests/append.spec.ts` and the
// batch-publication cases of `session.spec.ts`.
//
// Deviations forced by the port, declared here once:
// - A MoonBit `Array` has a value in every slot, so "rejects sparse arrays
//   before changing the log or surface" (`append.spec.ts:9`) has no fixture.
//   The empty and one-member batches below cover the remaining accepted shapes.
// - `SessionEventInput` is one record, not a positional `[type, data, opts?]`
//   tuple (see `session.mbt`'s header), so "accepts both call forms through an
//   append wrapper" (`append.spec.ts:47`) drives `append` and `append_batch`
//   directly instead of a `Proxy`.
// - No payload getters, so "assigns consecutive sequences after a candidate
//   getter appends an event" (`append.spec.ts:126`) is replaced by the
//   snapshot-before-assignment case, which is the observable half: sequences
//   come from the log length after the whole batch is detached.
// - No `internal/dispatch` veto: a listener failure is contained by the store,
//   so "rejects the entire group when dispatch validation vetoes its last
//   event" (`append.spec.ts:196`) has no producer; the invalid-member case
//   covers the surface rejection instead.

///|
/// One batch member carrying a payload and its optional surface intent.
fn batch_input(
  data : @session.SessionEventData,
  surface_op? : @session.SurfaceOp,
  source_event_seqs? : Array[@session.SessionSeq],
) -> @session.SessionAppendInput {
  { data, surface_op, source_event_seqs, }
}

///|
/// The seq values of an event array, the comparable form of the spec's
/// `events.map(event => event.seq)`.
fn event_seqs(events : Array[@session.SessionEvent]) -> Array[Int] {
  events.map(fn(event) { event.seq.value })
}

///|
/// The seq values of a surface node array.
fn node_seqs(nodes : Array[@session.SessionSeq]) -> Array[Int] {
  nodes.map(fn(node) { node.value })
}

///|
test "records nothing for an empty batch and accepts one member (append.spec.ts:39)" {
  let session = detached_session("empty-append")
  assert_eq(session.append_batch([]).length(), 0)
  assert_eq(session.seq().value, 0)
  let events = session.append_batch([
    batch_input(@session.TurnStart({ turn: 1, })),
  ])
  assert_eq(events.length(), 1)
  assert_eq(events[0].seq.value, 0)
  assert_true(events[0].data is TurnStart(_))
  assert_eq(session.seq().value, 1)
}

///|
test "assigns contiguous sequences from the log length (append.spec.ts:196)" {
  let session = detached_session("batch")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let events = session.append_batch([
    batch_input(@session.StepStart({ turn: 1, step: 1, })),
    batch_input(
      @session.UserMessage(user_message("u1", "hello")),
      surface_op=@session.Append,
    ),
  ])
  assert_eq(event_seqs(events), [1, 2])
  assert_eq(node_seqs(manager_nodes(session.surface())), [2])
  let messages = session.derive_messages()
  assert_eq(messages.length(), 1)
  assert_eq(messages[0].id, @llm.message_id("u1"))
  // The next batch continues from the committed length.
  let next = session.append_batch([
    batch_input(@session.StepEnd({ turn: 1, step: 1, })),
  ])
  assert_eq(event_seqs(next), [3])
}

///|
test "snapshots the whole batch before any sequence is assigned (append.spec.ts:108)" {
  let session = detached_session("snapshot-append")
  let payload : Map[String, Json] = { "value": Json::number(1.0) }
  let _ = session.append_batch([
    batch_input(@session.Extension("plugin:test/record", Json::object(payload))),
  ])
  // The caller's container is detached: mutating it after the batch cannot
  // reach the committed payload.
  payload["value"] = Json::number(2.0)
  let events = session.snapshot_events()
  match events[0].data {
    Extension(_, value) =>
      match value {
        Object(fields) =>
          assert_true(
            match fields.get("value") {
              Some(Number(number, ..)) => number == 1.0
              _ => false
            },
          )
        _ => fail("expected an object payload")
      }
    _ => fail("expected the extension payload")
  }
}

///|
test "keeps the committed log and surface when a later member is invalid (append.spec.ts:186)" {
  let session = detached_session("rejected-batch")
  let _ = append_user(session, "u0", "before")
  let before = session.derive_messages()
  let rejected = rejection(() => {
    let _ = session.append_batch([
      batch_input(
        @session.UserMessage(user_message("u1", "candidate")),
        surface_op=@session.Append,
      ),
      batch_input(
        @session.UserMessage(user_message("u2", "invalid")),
        surface_op=@session.Replace(seq(40), seq(41)),
      ),
    ])
  })
  assert_true(rejected.contains("surface"))
  assert_eq(session.seq().value, 1)
  assert_eq(node_seqs(manager_nodes(session.surface())), [0])
  assert_eq(session.derive_messages(), before)
}

///|
test "replaces an earlier member of the same batch (append.spec.ts:96)" {
  let session = detached_session("replace-append")
  let replacement = user_message("u1", "replacement")
  let _ = session.append_batch([
    batch_input(
      @session.UserMessage(user_message("u0", "original")),
      surface_op=@session.Append,
    ),
    batch_input(
      @session.UserMessage(replacement),
      surface_op=@session.Replace(seq(0), seq(0)),
      source_event_seqs=seqs([0]),
    ),
  ])
  assert_eq(node_seqs(manager_nodes(session.surface())), [1])
  let messages = session.derive_messages()
  assert_eq(messages.length(), 1)
  assert_eq(messages[0].id, @llm.message_id("u1"))
}

///|
test "resolves a header reference to an earlier member of the same batch" {
  // The batch plans against the combined committed-plus-candidate window, so
  // `developer/message` sees the `request/header` committed by member 0.
  let session = detached_session("header-batch")
  let _ = session.append_batch([
    batch_input(
      @session.RequestHeader({
        header: {
          config: fixture_config(),
          adapter_defaults: None,
          tools: Some([dev_tool("search", "Search")]),
        },
        reason: @session.Initial,
        starts_series: false,
      }),
    ),
    batch_input(
      @session.DeveloperMessage({
        turn: 1,
        step: 1,
        message: addition_message("dev-1"),
        header_seq: Some(seq(0)),
      }),
      surface_op=@session.Append,
    ),
  ])
  assert_eq(session.seq().value, 2)
  assert_eq(node_seqs(manager_nodes(session.surface())), [1])
}

///|
test "publishes each member after the complete batch is committed (append.spec.ts:59)" {
  let store = test_store()
  let session = store.create()
  let seen : Array[Int] = []
  let publication_matched : Array[Bool] = []
  let lengths : Array[Int] = []
  let surfaces : Array[Array[Int]] = []
  store.on_event((current, event) => {
    if !physical_equal(current, session) {
      return
    }
    seen.push(event.seq.value)
    publication_matched.push(
      match current.current_batch_publication() {
        Some(published) => published.seq == event.seq
        None => false
      },
    )
    lengths.push(current.seq().value)
    surfaces.push(node_seqs(manager_nodes(current.surface())))
  })
  let _ = session.append_batch([
    batch_input(@session.TurnStart({ turn: 1, })),
    batch_input(
      @session.UserMessage(user_message("u1", "visible")),
      surface_op=@session.Append,
    ),
  ])
  assert_eq(seen, [0, 1])
  assert_eq(publication_matched, [true, true])
  // Every member observed the complete committed batch.
  assert_eq(lengths, [2, 2])
  assert_eq(surfaces, [[1], [1]])
  assert_eq(session.current_batch_publication(), None)
}

///|
test "snapshots the event listeners once for the whole batch (append.spec.ts:59)" {
  // Upstream #appendEvents collects every member's callback list before the
  // log push, so a listener registered while member 0 publishes must not see
  // member 1 of the same batch. It does see the next append.
  let store = test_store()
  let session = store.create()
  let early : Array[Int] = []
  let late : Array[Int] = []
  store.on_event((current, event) => {
    if !physical_equal(current, session) {
      return
    }
    early.push(event.seq.value)
    if event.seq.value == 0 {
      store.on_event((current, event) => {
        if physical_equal(current, session) {
          late.push(event.seq.value)
        }
      })
    }
  })
  let _ = session.append_batch([
    batch_input(@session.TurnStart({ turn: 1, })),
    batch_input(@session.StepStart({ turn: 1, step: 1, })),
  ])
  assert_eq(early, [0, 1])
  assert_eq(late, [])
  let _ = session.append(@session.StepEnd({ turn: 1, step: 1, }))
  assert_eq(early, [0, 1, 2])
  assert_eq(late, [2])
}

///|
test "contains a reentrant append while publishing the remaining members (append.spec.ts:138)" {
  let (store, warnings) = store_with_warnings()
  let session = store.create()
  let seen : Array[Int] = []
  store.on_event((current, event) => {
    if physical_equal(current, session) && event.seq.value == 0 {
      let _ = current.append(
        @session.RequestContextRecord({
          provider: "mock",
          model: "mock",
          context_window: None,
          system_prompt_update: None,
        }),
      )
    }
  })
  store.on_event((current, event) => {
    if physical_equal(current, session) {
      seen.push(event.seq.value)
    }
  })
  let _ = session.append_batch([
    batch_input(@session.TurnStart({ turn: 1, })),
    batch_input(@session.StepStart({ turn: 1, step: 1, })),
  ])
  assert_eq(session.seq().value, 2)
  assert_eq(seen, [0, 1])
  assert_eq(warnings.length(), 1)
  assert_true(warnings[0].contains("session append cannot reenter"))
}

///|
test "detaches only after every member has been observed (append.spec.ts:166)" {
  let store = test_store()
  let session = store.prepare()
  let detach = store.enter(session)
  store.announce(session)
  let seen : Array[Int] = []
  let still_live : Array[Bool] = []
  store.on_event((current, event) => {
    still_live.push(store.get(current.id()) is Some(_))
    detach()
    seen.push(event.seq.value)
  })
  let _ = session.append_batch([
    batch_input(@session.TurnStart({ turn: 1, })),
    batch_input(@session.StepStart({ turn: 1, step: 1, })),
  ])
  assert_eq(seen, [0, 1])
  assert_eq(still_live, [true, true])
  assert_true(store.get(session.id()) is None)
}

///|
test "checks store membership even for an empty batch" {
  // `prepare` leaves the Session store-owned but unentered, which refuses
  // writes before the batch length is even read.
  let store = test_store()
  let session = store.prepare()
  let rejected = rejection(() => {
    let _ = session.append_batch([])
  })
  assert_eq(
    rejected,
    "session \"\{session.id().value}\" cannot append outside a SessionStore",
  )
}
