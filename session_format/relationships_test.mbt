// Black-box tests for native v4 lifecycle relationships.
//
// Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/relationships.spec.ts` (218
// lines). The TS suite drives `reopen()` — encode, decode, restore, adopt as a
// `Session`, derive messages — and so does `v4_reopen` here.

// ---------------------------------------------------------------------------
// Ordinary tool exchanges

///|
test "retains valid ordinary tool exchanges and open interrupted tails" {
  let rows = v4_concat(
    v4_concat(v4_begin(), [v4_input("user"), v4_assistant()]),
    v4_concat([v4_tool_call(), v4_result()], v4_end()),
  )
  match v4_reopen(rows, false, None) {
    Ok(messages) => {
      assert_eq(messages.length(), 3)
      assert_eq(messages[0].role, @llm.User)
      assert_eq(messages[1].role, @llm.Assistant)
      assert_eq(messages[2].role, @llm.Tool)
    }
    Err(error) => abort("valid exchange was rejected: " + error)
  }
}

///|
test "rejects malformed lifecycle ordering" {
  let cases : Array[(String, Array[Json])] = [
    (
      "turn order",
      [v4_row("turn/start", Json::object({ "turn": Json::number(2.0) }))],
    ),
    (
      "duplicate turn",
      [
        v4_row("turn/start", Json::object({ "turn": Json::number(1.0) })),
        v4_row("turn/start", Json::object({ "turn": Json::number(1.0) })),
      ],
    ),
    (
      "unopened turn end",
      [
        v4_row(
          "turn/end",
          Json::object({
            "turn": Json::number(1.0),
            "reason": Json::object({ "kind": Json::string("completed") }),
          }),
        ),
      ],
    ),
    (
      "open step at turn end",
      v4_concat(v4_begin(), [
        v4_row(
          "turn/end",
          Json::object({
            "turn": Json::number(1.0),
            "reason": Json::object({ "kind": Json::string("completed") }),
          }),
        ),
      ]),
    ),
    ("unopened step", [v4_row("step/start", Json::object(v4_step()))]),
    (
      "step sequence",
      v4_concat(
        [v4_row("turn/start", Json::object({ "turn": Json::number(1.0) }))],
        [
          v4_row(
            "step/start",
            Json::object({
              "turn": Json::number(1.0),
              "step": Json::number(2.0),
            }),
          ),
        ],
      ),
    ),
    (
      "mismatched step end",
      v4_concat(v4_begin(), [
        v4_row(
          "step/end",
          Json::object({ "turn": Json::number(2.0), "step": Json::number(1.0) }),
        ),
      ]),
    ),
    ("assistant outside step", [v4_assistant(content=[])]),
    (
      "assistant attempt outside step",
      [
        v4_row(
          "assistant/attempt",
          Json::object({
            "turn": Json::number(1.0),
            "step": Json::number(1.0),
            "stream": Json::array([]),
          }),
        ),
      ],
    ),
    ("tool without advertisement", v4_concat(v4_begin(), [v4_tool_call()])),
    ("result without advertisement", v4_concat(v4_begin(), [v4_result()])),
    (
      "repeated advertisement",
      v4_concat(v4_begin(), [
        v4_assistant(content=[v4_call_block(), v4_call_block()]),
      ]),
    ),
    (
      "changed tool name",
      v4_concat(v4_concat(v4_begin(), [v4_assistant()]), [
        v4_row(
          "tool/call",
          Json::object({
            "turn": Json::number(1.0),
            "step": Json::number(1.0),
            "callId": Json::string("call"),
            "name": Json::string("other"),
            "arguments": Json::string("{}"),
          }),
        ),
      ]),
    ),
    (
      "changed tool arguments",
      v4_concat(v4_concat(v4_begin(), [v4_assistant()]), [
        v4_row(
          "tool/call",
          Json::object({
            "turn": Json::number(1.0),
            "step": Json::number(1.0),
            "callId": Json::string("call"),
            "name": Json::string("read"),
            "arguments": Json::string("[]"),
          }),
        ),
      ]),
    ),
    (
      "repeated start",
      v4_concat(v4_concat(v4_begin(), [v4_assistant(), v4_tool_call()]), [
        v4_tool_call(),
      ]),
    ),
    (
      "unstarted success",
      v4_concat(v4_concat(v4_begin(), [v4_assistant()]), [v4_result()]),
    ),
    (
      "repeated result",
      v4_concat(
        v4_concat(v4_begin(), [v4_assistant(), v4_tool_call(), v4_result()]),
        [v4_result()],
      ),
    ),
    (
      "unresolved advertised call",
      v4_concat(v4_concat(v4_begin(), [v4_assistant()]), v4_end()),
    ),
    (
      "unresolved started call",
      v4_concat(
        v4_concat(v4_begin(), [v4_assistant(), v4_tool_call()]),
        v4_end(),
      ),
    ),
    ("header outside turn", [v4_request()]),
    (
      "context outside turn",
      [
        v4_row(
          "request/context",
          Json::object({
            "provider": Json::string("mock"),
            "model": Json::string("mock"),
          }),
        ),
      ],
    ),
  ]
  for entry in cases {
    let (name, rows) = entry
    let outcome = v4_rejects(rows, false, None)
    if outcome == "accepted" {
      assert_eq(name, "accepted-but-should-be-rejected")
    }
  }
}

///|
test "accepts exact not-started repairs with historical identity suffixes" {
  let repair_text = "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed."
  let error = Json::object({
    "name": Json::string("ToolNotStartedError"),
    "code": Json::string("TOOL_NOT_STARTED"),
  })
  let make = fn(message_id : String, text : String) {
    let fields = v4_step()
    fields["message"] = Json::object({
      "id": Json::string(message_id),
      "role": Json::string("tool"),
      "source": Json::object({
        "kind": Json::string("tool"),
        "callId": Json::string("call"),
      }),
      "toolCallId": Json::string("call"),
      "isError": Json::boolean(true),
      "content": Json::array([
        Json::object({
          "type": Json::string("text"),
          "text": Json::string(text),
        }),
      ]),
    })
    fields["error"] = error
    v4_surface_row("tool/result", Json::object(fields), Json::string("append"))
  }
  let valid = make("interrupted-tool-result-call-200", repair_text)
  assert_true(
    v4_accepts(
      v4_concat(v4_concat(v4_begin(), [v4_assistant()]), [valid]),
      false,
      None,
    ),
  )
  for
    message_id in [
      "made-up", "interrupted-tool-result-call-01", "interrupted-tool-result-call-9007199254740992",
    ] {
    assert_true(
      !v4_accepts(
        v4_concat(v4_concat(v4_begin(), [v4_assistant()]), [
          make(message_id, repair_text),
        ]),
        false,
        None,
      ),
    )
  }
  assert_true(
    !v4_accepts(
      v4_concat(v4_concat(v4_begin(), [v4_assistant()]), [
        make("interrupted-tool-result-call-200", "invented repair"),
      ]),
      false,
      None,
    ),
  )
}

// ---------------------------------------------------------------------------
// Compaction

///|
/// One compaction transaction over the first user message.
fn v4_compact() -> Array[Json] {
  let summary = Json::object({
    "compactionId": Json::string("c"),
    "sourceCommandId": Json::string("cmd"),
    "summary": Json::array([
      Json::object({
        "type": Json::string("text"),
        "text": Json::string("summary"),
      }),
    ]),
    "shadowedRange": Json::object({
      "start": Json::number(1.0),
      "end": Json::number(1.0),
    }),
    "shadowedSeqs": Json::array([Json::number(1.0)]),
    "shadowedTokenCount": Json::number(1.0),
    "provider": Json::string("mock"),
    "model": Json::string("mock"),
  })
  let checkpoint = v4_surface_row(
    "user/message",
    Json::object({
      "id": Json::string("checkpoint"),
      "role": Json::string("user"),
      "source": Json::object({
        "kind": Json::string("compact-checkpoint"),
        "compactionId": Json::string("c"),
        "sourceCommandId": Json::string("cmd"),
      }),
      "content": Json::array([
        Json::object({
          "type": Json::string("text"),
          "text": Json::string("summary"),
        }),
      ]),
    }),
    Json::object({
      "op": Json::string("replace"),
      "startSeq": Json::number(1.0),
      "endSeq": Json::number(1.0),
    }),
  )
  let checkpoint = match checkpoint {
    Object(fields) => {
      fields["sourceEventSeqs"] = Json::array([
        Json::number(1.0),
        Json::number(2.0),
        Json::number(3.0),
      ])
      Json::object(fields)
    }
    _ => checkpoint
  }
  [
    v4_row("turn/start", Json::object({ "turn": Json::number(1.0) })),
    v4_input("user"),
    v4_row(
      "compaction/start",
      Json::object({
        "compactionId": Json::string("c"),
        "turn": Json::number(1.0),
        "sourceCommandId": Json::string("cmd"),
      }),
    ),
    v4_row("compaction/summary", summary),
    checkpoint,
    v4_row(
      "compaction/end",
      Json::object({
        "compactionId": Json::string("c"),
        "sourceCommandId": Json::string("cmd"),
        "turn": Json::number(1.0),
      }),
    ),
    v4_row(
      "turn/end",
      Json::object({
        "turn": Json::number(1.0),
        "reason": Json::object({ "kind": Json::string("completed") }),
      }),
    ),
  ]
}

///|
test "retains matching checkpoint sources and inherited unfinished compactions" {
  match v4_reopen(v4_compact(), false, None) {
    Ok(messages) => assert_eq(messages.length(), 1)
    Err(error) => abort("compaction fixture was rejected: " + error)
  }
  let inherited = v4_concat(
    [
      v4_row(
        "compaction/start",
        Json::object({
          "compactionId": Json::string("old"),
          "turn": Json::null(),
        }),
      ),
    ],
    v4_concat(
      v4_begin(),
      v4_concat(v4_end(), [
        v4_row(
          "session/end-seed",
          Json::object({ "inherited": Json::boolean(true) }),
        ),
      ]),
    ),
  )
  assert_true(v4_accepts(inherited, true, Some("parent")))
  assert_true(
    v4_accepts(
      [
        v4_row(
          "compaction/start",
          Json::object({
            "compactionId": Json::string("c"),
            "turn": Json::null(),
          }),
        ),
        v4_row(
          "compaction/end",
          Json::object({
            "compactionId": Json::string("c"),
            "turn": Json::null(),
            "error": Json::string("cancelled"),
          }),
        ),
      ],
      false,
      None,
    ),
  )
  // An open tail keeps its transaction.
  let open_tail : Array[Json] = []
  let mut index = 0
  while index < 5 {
    open_tail.push(v4_compact()[index])
    index = index + 1
  }
  assert_true(v4_accepts(open_tail, false, None))
}

///|
test "rejects malformed compaction transactions" {
  let compact = v4_compact()
  let cases : Array[(String, Array[Json])] = [
    (
      "checkpoint identity",
      v4_change(compact, 4, {
        "source": Json::object({
          "kind": Json::string("compact-checkpoint"),
          "compactionId": Json::string("WRONG"),
          "sourceCommandId": Json::string("cmd"),
        }),
      }),
    ),
    (
      "checkpoint command",
      v4_change(compact, 4, {
        "source": Json::object({
          "kind": Json::string("compact-checkpoint"),
          "compactionId": Json::string("c"),
          "sourceCommandId": Json::string("WRONG"),
        }),
      }),
    ),
    (
      "summary identity",
      v4_change(compact, 3, { "compactionId": Json::string("WRONG") }),
    ),
    (
      "end identity",
      v4_change(compact, 5, { "compactionId": Json::string("WRONG") }),
    ),
    ("end turn", v4_change(compact, 5, { "turn": Json::null() })),
    ("start turn", v4_change(compact, 2, { "turn": Json::null() })),
    ("wrong span", v4_change(compact, 3, { "shadowedSeqs": Json::array([]) })),
    (
      "missing span",
      v4_change(compact, 3, {
        "shadowedRange": Json::object({
          "start": Json::number(0.0),
          "end": Json::number(0.0),
        }),
        "shadowedSeqs": Json::array([Json::number(0.0)]),
      }),
    ),
    (
      "overlap",
      v4_concat(v4_prefix(compact, 3), [
        v4_row(
          "compaction/start",
          Json::object({
            "compactionId": Json::string("second"),
            "turn": Json::number(1.0),
          }),
        ),
      ]),
    ),
    ("repeated summary", v4_concat(v4_prefix(compact, 4), [compact[3]])),
    ("success without summary", v4_concat(v4_prefix(compact, 3), [compact[5]])),
    ("turn closes transaction", v4_concat(v4_prefix(compact, 3), [compact[6]])),
    (
      "unowned end",
      [
        v4_row(
          "compaction/end",
          Json::object({
            "compactionId": Json::string("c"),
            "turn": Json::null(),
          }),
        ),
      ],
    ),
  ]
  for entry in cases {
    let (name, rows) = entry
    let outcome = v4_rejects(rows, false, None)
    if outcome == "accepted" {
      assert_eq(name, "accepted-but-should-be-rejected")
    }
  }
}

///|
/// The first `count` rows of one fixture.
fn v4_prefix(rows : Array[Json], count : Int) -> Array[Json] {
  let prefix : Array[Json] = []
  let mut index = 0
  while index < count {
    prefix.push(rows[index])
    index = index + 1
  }
  prefix
}

// ---------------------------------------------------------------------------
// PTC and retries

///|
/// One PTC dispatch row.
fn v4_dispatch(start : Bool, changes : Map[String, Json]) -> Json {
  let fields : Map[String, Json] = {
    "rootCallId": Json::string("root"),
    "parentCallId": Json::string("root"),
    "subCallId": Json::string("child"),
    "name": Json::string("read"),
    "arguments": Json::object({ "a": Json::number(1.0), "b": Json::number(2.0) }),
  }
  for key, value in changes {
    fields[key] = value
  }
  v4_row(
    if start {
      "tool/ptc-dispatch-start"
    } else {
      "tool/ptc-dispatch"
    },
    Json::object(fields),
  )
}

///|
test "accepts PTC nesting and settlements with equal argument objects" {
  let rows = v4_concat(v4_begin(), [
    v4_dispatch(true, {}),
    v4_dispatch(true, {
      "subCallId": Json::string("grandchild"),
      "parentCallId": Json::string("child"),
    }),
    v4_dispatch(false, {
      "subCallId": Json::string("grandchild"),
      "parentCallId": Json::string("child"),
    }),
    v4_dispatch(false, {
      "arguments": Json::object({
        "b": Json::number(2.0),
        "a": Json::number(1.0),
      }),
    }),
  ])
  assert_true(v4_accepts(v4_concat(rows, v4_end()), false, None))
}

///|
test "rejects malformed PTC dispatches" {
  let cases : Array[Array[Json]] = [
    [v4_dispatch(true, {})],
    v4_concat(v4_begin(), [v4_dispatch(false, {})]),
    v4_concat(v4_begin(), [v4_dispatch(true, {}), v4_dispatch(true, {})]),
    v4_concat(v4_begin(), [
      v4_dispatch(true, {}),
      v4_dispatch(false, {}),
      v4_dispatch(false, {}),
    ]),
    v4_concat(v4_begin(), [
      v4_dispatch(true, { "parentCallId": Json::string("unknown") }),
    ]),
    v4_concat(v4_begin(), [
      v4_dispatch(true, {}),
      v4_dispatch(false, { "rootCallId": Json::string("different") }),
    ]),
    v4_concat(v4_begin(), [
      v4_dispatch(true, {}),
      v4_dispatch(false, { "arguments": Json::object({}) }),
    ]),
    v4_concat(v4_begin(), [
      v4_dispatch(true, {}),
      v4_dispatch(false, { "name": Json::string("different") }),
    ]),
  ]
  for rows in cases {
    assert_true(v4_rejects(rows, false, None) != "accepted")
  }
}

///|
/// One retry scheduling row.
fn v4_retry(changes : Map[String, Json]) -> Json {
  let fields = v4_step()
  fields["retryId"] = Json::string("retry")
  fields["retry"] = Json::number(1.0)
  fields["provider"] = Json::string("mock")
  fields["policyKey"] = Json::string("policy")
  for key, value in changes {
    fields[key] = value
  }
  v4_row("llm/retry", Json::object(fields))
}

///|
/// One retry start row.
fn v4_retry_start(changes : Map[String, Json]) -> Json {
  let fields = v4_step()
  fields["retryId"] = Json::string("retry")
  fields["retry"] = Json::number(1.0)
  for key, value in changes {
    fields[key] = value
  }
  v4_row("llm/retry-started", Json::object(fields))
}

///|
test "accepts retry chains including retries scheduled after the step ends" {
  let rows = v4_concat(v4_concat(v4_begin(), [v4_request()]), [
    v4_retry({}),
    v4_retry_start({}),
    v4_retry({ "retry": Json::number(2.0) }),
    v4_retry_start({ "retry": Json::number(2.0) }),
    v4_row("step/end", Json::object(v4_step())),
    v4_retry({ "retry": Json::number(3.0) }),
  ])
  assert_true(
    v4_accepts(
      v4_concat(rows, [
        v4_row(
          "turn/end",
          Json::object({
            "turn": Json::number(1.0),
            "reason": Json::object({ "kind": Json::string("completed") }),
          }),
        ),
      ]),
      false,
      None,
    ),
  )
}

///|
test "rejects malformed retry chains" {
  let cases : Array[Array[Json]] = [
    [v4_retry({})],
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({ "step": Json::number(2.0) }),
    ]),
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({ "provider": Json::string("other") }),
    ]),
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({ "retry": Json::number(2.0) }),
    ]),
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({}),
      v4_retry({ "retry": Json::number(2.0), "retryId": Json::string("other") }),
    ]),
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({}),
      v4_retry({ "policyKey": Json::string("other") }),
    ]),
    [v4_retry_start({})],
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({}),
      v4_retry_start({ "step": Json::number(2.0) }),
    ]),
    v4_concat(v4_begin(), [
      v4_request(),
      v4_retry({}),
      v4_retry_start({}),
      v4_retry_start({}),
    ]),
  ]
  for rows in cases {
    assert_true(v4_rejects(rows, false, None) != "accepted")
  }
}

// ---------------------------------------------------------------------------
// Commands and titles

///|
/// One command/run row.
fn v4_command_run() -> Json {
  v4_row(
    "command/run",
    Json::object({
      "commandId": Json::string("cmd"),
      "name": Json::string("test"),
      "source": Json::object({ "kind": Json::string("user") }),
    }),
  )
}

///|
test "requires command completion to cite its run and an earlier success" {
  let done = v4_row(
    "command/done",
    Json::object({
      "commandId": Json::string("cmd"),
      "kind": Json::string("success"),
      "sourceEventSeq": Json::number(1.0),
    }),
  )
  assert_true(
    v4_accepts(
      [
        v4_command_run(),
        v4_input("user"),
        done,
        v4_row(
          "command/done",
          Json::object({
            "commandId": Json::string("cmd"),
            "kind": Json::string("error"),
          }),
        ),
      ],
      false,
      None,
    ),
  )
  assert_true(!v4_accepts([done], false, None))
  assert_true(!v4_accepts([v4_command_run(), v4_command_run()], false, None))
  assert_true(!v4_accepts([v4_command_run(), done], false, None))
  let wrong_kind = v4_change([v4_command_run(), v4_input("user"), done], 2, {
    "kind": Json::string("error"),
  })
  assert_true(!v4_accepts(wrong_kind, false, None))
  let out_of_range = v4_change([v4_command_run(), v4_input("user"), done], 2, {
    "sourceEventSeq": Json::number(10.0),
  })
  assert_true(!v4_accepts(out_of_range, false, None))
}

///|
test "requires titles to cite distinct earlier human messages" {
  let title = v4_row(
    "session/title",
    Json::object({
      "title": Json::string("Example"),
      "source": Json::object({ "kind": Json::string("generated") }),
      "messageSeqs": Json::array([Json::number(0.0)]),
    }),
  )
  let title_request = v4_row(
    "session/title-llm-request",
    Json::object({
      "messageSeqs": Json::array([Json::number(0.0)]),
      "messages": Json::array([
        Json::object({
          "id": Json::string("title"),
          "role": Json::string("user"),
          "source": Json::object({
            "kind": Json::string("dsh-session-title-llm"),
          }),
          "content": Json::array([
            Json::object({
              "type": Json::string("text"),
              "text": Json::string("frame"),
            }),
          ]),
        }),
      ]),
    }),
  )
  let manual = v4_row(
    "session/title",
    Json::object({
      "title": Json::string("Manual"),
      "source": Json::object({ "kind": Json::string("user") }),
      "messageSeqs": Json::array([]),
    }),
  )
  assert_true(
    v4_accepts([v4_input("user"), title, title_request, manual], false, None),
  )
  assert_true(!v4_accepts([v4_input("external"), title], false, None))
  assert_true(
    !v4_accepts(
      [
        v4_input("user"),
        v4_change([title], 0, {
          "source": Json::object({ "kind": Json::string("user") }),
        })[0],
      ],
      false,
      None,
    ),
  )
  assert_true(
    !v4_accepts(
      [
        v4_input("user"),
        v4_change([title], 0, {
          "messageSeqs": Json::array([Json::number(0.0), Json::number(0.0)]),
        })[0],
      ],
      false,
      None,
    ),
  )
  assert_true(
    !v4_accepts(
      [
        v4_input("user"),
        v4_change([title], 0, {
          "messageSeqs": Json::array([Json::number(1.0)]),
        })[0],
      ],
      false,
      None,
    ),
  )
}

// ---------------------------------------------------------------------------
// Protected system head

///|
/// One appended system message.
fn v4_system() -> Json {
  v4_surface_row(
    "system/message",
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("system"),
        "source": Json::object({ "kind": Json::string("system-prompt") }),
        "content": Json::array([
          Json::object({
            "type": Json::string("text"),
            "text": Json::string("system"),
          }),
        ]),
      }),
    }),
    Json::string("append"),
  )
}

///|
test "keeps the first system head protected across exact replacements" {
  let replacement = v4_surface_row(
    "system/message",
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("system"),
        "source": Json::object({ "kind": Json::string("system-prompt") }),
        "content": Json::array([
          Json::object({
            "type": Json::string("text"),
            "text": Json::string("system"),
          }),
        ]),
      }),
    }),
    Json::object({
      "op": Json::string("replace"),
      "startSeq": Json::number(2.0),
      "endSeq": Json::number(2.0),
    }),
  )
  let replacement = match replacement {
    Object(fields) => {
      fields["sourceEventSeqs"] = Json::array([Json::number(2.0)])
      Json::object(fields)
    }
    _ => replacement
  }
  assert_true(
    v4_accepts(
      v4_concat(
        v4_concat(v4_begin(), [v4_system(), v4_input("user"), replacement]),
        v4_concat([v4_system()], v4_end()),
      ),
      false,
      None,
    ),
  )
  assert_true(
    !v4_accepts(
      v4_concat(v4_begin(), [v4_input("user"), v4_system()]),
      false,
      None,
    ),
  )
  // Replacing the protected head with a non-system node is refused.
  let user_replacement = match v4_input("user") {
    Object(fields) => {
      fields["surfaceOp"] = Json::object({
        "op": Json::string("replace"),
        "startSeq": Json::number(2.0),
        "endSeq": Json::number(2.0),
      })
      fields["sourceEventSeqs"] = Json::array([Json::number(2.0)])
      Json::object(fields)
    }
    _ => v4_input("user")
  }
  assert_true(
    !v4_accepts(
      v4_concat(v4_begin(), [v4_system(), v4_input("user"), user_replacement]),
      false,
      None,
    ),
  )
}

// ---------------------------------------------------------------------------
// Attribution

///|
test "preserves ignorable payloads and unknown attribution metadata" {
  let opaque_event = Json::object({
    "type": Json::string("external/event"),
    "ignorable": Json::boolean(true),
    "data": Json::object({ "arbitrary": Json::boolean(true) }),
  })
  let artifact = match
    v4_artifact([opaque_event, v4_input("external")], false, None) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  let restored = match
    restore_released_v4_artifact(
      artifact,
      v4_add_type(v4_known_types(), "external/event"),
    ) {
    Ok(restored) => restored
    Err(error) => abort("ignorable payload was refused: " + error.message())
  }
  assert_eq(restored.events[0].data.stringify(), "{\"arbitrary\":true}")
  let session = match v4_session(restored) {
    Ok(session) => session
    Err(error) => abort("session adoption failed: " + error)
  }
  let messages = session.derive_messages() catch {
    _ => abort("derived messages were rejected")
  }
  assert_eq(messages.length(), 1)
  assert_eq(messages[0].source, @llm.Named("external", @llm.Undeclared))
}
