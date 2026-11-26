// Whitebox cases for the execution pipeline's internal invariants.
//
// These reach the module's private helpers directly — the error-identity
// mapping, the feedback rendering, the canonical mark, the per-call record, and
// the fallback continuations — so a regression in any of them fails here with a
// precise message rather than surfacing as a confusing blackbox failure.

///|
/// A registry-minted execution for the helpers that take one.
fn wb_execution(name : String) -> ToolExecution {
  {
    call_id: @llm.tool_call_id("c1"),
    root_call_id: @llm.tool_call_id("c1"),
    name,
    schema: None,
    arguments: Json::null(),
    agent: None,
    parent: None,
    token: tool_execution_token("wb"),
  }
}

///|
/// The text of every content block, in order.
fn wb_texts(content : Array[@llm.ContentBlock]) -> Array[String] {
  let texts : Array[String] = []
  for block in content {
    match block {
      @llm.Text(text) => texts.push(text.text)
      _ => texts.push("")
    }
  }
  texts
}

///|
/// A `Json` object with a single `text` string member.
fn wb_object(text : String) -> Json {
  Json::object({ "text": Json::string(text) })
}

///|
test "the error-identity mapping covers HarnessError and every ported suberror (index.ts:644)" {
  assert_eq(
    execution_error_info(@llm.harness_error("boom", "BOOM")),
    Some({ name: "HarnessError", code: "BOOM", reason: None, }),
  )
  assert_eq(
    execution_error_info(ToolNotFoundError("nope", None)),
    Some({ name: "ToolNotFoundError", code: "UNKNOWN_TOOL", reason: None, }),
  )
  assert_eq(
    execution_error_info(ToolOutputError("t", ["bad"])),
    Some({ name: "ToolOutputError", code: "INVALID_TOOL_OUTPUT", reason: None, }),
  )
  assert_eq(
    execution_error_info(ToolArgsError(["bad"])),
    Some({ name: "ToolArgsError", code: "INVALID_ARGS", reason: None, }),
  )
  assert_eq(
    execution_error_info(ToolContextUnavailableError("no agent")),
    Some({
      name: "ToolContextUnavailableError",
      code: TOOL_CONTEXT_UNAVAILABLE,
      reason: None,
    }),
  )
  assert_eq(
    execution_error_info(JsonSchemaError(["bad"])),
    Some({ name: "JsonSchemaError", code: "UNSUPPORTED_SCHEMA", reason: None, }),
  )
  // A plain `Failure` is the port's `throw new Error(...)`: no identity, which
  // is exactly what `error instanceof HarnessError` answers in TS.
  assert_eq(execution_error_info(Failure("plain")), None)
}

///|
test "the error message reads each failure's own message (index.ts:610)" {
  assert_eq(execution_error_message(@llm.harness_error("boom", "BOOM")), "boom")
  assert_eq(execution_error_message(Failure("plain")), "plain")
  assert_eq(
    execution_error_message(ToolNotFoundError("ghost", None)),
    "unknown tool \"ghost\"",
  )
  assert_eq(
    execution_error_message(ToolOutputError("t", ["a", "b"])),
    "tool \"t\" returned invalid output: a; b",
  )
}

///|
test "the block-feedback message joins text blocks and names the rest (index.ts:627)" {
  assert_eq(
    failure_message_from_content([]),
    "tool result blocked by post-execute policy",
  )
  assert_eq(
    failure_message_from_content([
      @llm.Text({ text: "first", }),
      @llm.Text({ text: "second", }),
    ]),
    "first\nsecond",
  )
  // A non-text block keeps its place in the join, named rather than dropped.
  assert_eq(
    failure_message_from_content([
      @llm.Reasoning({ text: "hidden", }),
      @llm.Text({ text: "shown", }),
    ]),
    "[reasoning content]\nshown",
  )
}

///|
test "the canonical mark is per dispatch and survives a copy (index.ts:1793)" {
  let outer = tool_execution_token("outer")
  let inner = tool_execution_token("inner")
  let plain = tool_execution_success(value=Json::string("v"), content=[])
  assert_eq(plain.canonical_for(), None)
  let marked = plain.mark_canonical(outer)
  assert_eq(marked.canonical_for(), Some(outer))
  assert_true(marked.canonical_for() != Some(inner))
  // Copying a marked result keeps the mark, so an enrichment step cannot
  // accidentally make a canonical result look foreign.
  let recopied = marked.with_contexts(Some([]))
  assert_eq(recopied.canonical_for(), Some(outer))
  // A wrapper-authored result starts unmarked, which is what forces
  // re-derivation.
  assert_eq(
    tool_execution_failure(error=tool_failure(message="m"), content=[]).canonical_for(),
    None,
  )
}

///|
test "a tool-owned finalizer is snapshotted before the body runs (index.ts:1415)" {
  // The record is the only place the finalizer lives, and `create_execution`
  // fills it from the definition visible at call time. Dropping the definition
  // afterwards must not change which callback the call runs.
  let seen : Array[String] = []
  let record : ExecutionRecord = {
    finalizer: Some(fn(_exec, _result) {
      seen.push("ran")
      None
    }),
    projector: None,
    tool_set: None,
    deferred_contexts: [],
    concludes_turn: false,
  }
  let execution = wb_execution("t")
  let result = tool_execution_success(value=Json::string("v"), content=[])
  let finalized = apply_final_content(record, execution, result)
  assert_eq(seen, ["ran"])
  assert_eq(finalized.value(), Some(Json::string("v")))
}

///|
test "a finalizer that returns content replaces only the content (index.ts:1658)" {
  let record : ExecutionRecord = {
    finalizer: Some(fn(_exec, _result) {
      Some([@llm.Text({ text: "replaced", })])
    }),
    projector: None,
    tool_set: None,
    deferred_contexts: [],
    concludes_turn: false,
  }
  let result = tool_execution_success(
    value=Json::string("kept"),
    content=[@llm.Text({ text: "original", })],
    meta=wb_object("meta"),
  )
  let finalized = apply_final_content(record, wb_execution("t"), result)
  assert_eq(wb_texts(finalized.content()), ["replaced"])
  // Every other field stays registry-owned.
  assert_eq(finalized.value(), Some(Json::string("kept")))
  assert_eq(finalized.meta(), Some(wb_object("meta")))
}

///|
test "the per-call record holds the deferred contexts and the conclusion flag (index.ts:401)" {
  let step : PreparedExecution = {
    execution: wb_execution("t"),
    record: {
      finalizer: None,
      projector: None,
      tool_set: None,
      deferred_contexts: [],
      concludes_turn: false,
    },
  }
  let context = run_context_for(step)
  assert_eq(context.name, "t")
  assert_eq(context.token, step.execution.token)
  assert_eq(step.record.deferred_contexts.length(), 0)
  (context.defer_context)(
    @llm.create_user_message(
      id=@llm.message_id("m1"),
      content=[@llm.Text({ text: "deferred", })],
      source=@llm.Named("probe", @llm.Undeclared),
    ),
  )
  assert_eq(step.record.deferred_contexts.length(), 1)
  assert_false(step.record.concludes_turn)
  (context.conclude_turn)()
  assert_true(step.record.concludes_turn)
}

///|
test "materializing re-copies the meta and leaves the rest of the result alone (index.ts:1856)" {
  let meta = wb_object("meta")
  let result = tool_execution_success(
    value=Json::number(1.0),
    content=[@llm.Text({ text: "c", })],
    meta~,
  )
  let materialized = materialize_final_result(result)
  match materialized.meta() {
    Some(copied) => assert_true(@util.deep_equal_json(copied, meta))
    None => abort("expected the meta to survive materialization")
  }
  assert_eq(materialized.value(), Some(Json::number(1.0)))
  assert_eq(materialized.content().length(), 1)
  assert_false(materialized.is_error())
}

///|
test "the exported accessors agree with each other on both arms" {
  let success = tool_execution_success(
    value=Json::string("v"),
    content=[@llm.Text({ text: "c", })],
    additional_contexts=[],
    concludes_turn=true,
  )
  assert_false(success.is_error())
  assert_eq(success.error(), None)
  assert_true(success.concludes_turn())

  let failure = tool_execution_failure(
    error=tool_failure(
      message="m",
      info=tool_error_info(name="N", code="C", reason="why"),
    ),
    content=[@llm.Text({ text: "Error: m", })],
  )
  assert_true(failure.is_error())
  assert_eq(failure.value(), None)
  // `concludesTurn` is declared only on the success arm.
  assert_false(failure.concludes_turn())
  match failure.error() {
    Some(error) => {
      assert_eq(error.message, "m")
      match error.info {
        Some(info) => assert_eq(info.reason, Some("why"))
        None => abort("expected the identity to survive")
      }
    }
    None => abort("expected a failure detail")
  }
}

///|
test "the exported vocabulary builders round-trip through their accessors" {
  assert_eq(
    approval_request(
      agent=@scope.ScopeKey::new(),
      tool_name="t",
      call_id=@llm.tool_call_id("c"),
      reason="why",
    ).tool_name,
    "t",
  )
  assert_eq(
    approval_request(
      agent=@scope.ScopeKey::new(),
      tool_name="t",
      call_id=@llm.tool_call_id("c"),
    ).reason,
    None,
  )

  let output_error = tool_output_error("t", ["a", "b"])
  assert_eq(ToolOutputError::name(output_error), "ToolOutputError")
  assert_eq(ToolOutputError::code(output_error), "INVALID_TOOL_OUTPUT")
  assert_eq(ToolOutputError::violations(output_error), ["a", "b"])
  assert_eq(
    ToolOutputError::message(output_error),
    "tool \"t\" returned invalid output: a; b",
  )

  let not_found = tool_not_found_error("nope")
  assert_eq(ToolNotFoundError::name(not_found), "ToolNotFoundError")
  assert_eq(ToolNotFoundError::code(not_found), "UNKNOWN_TOOL")

  assert_eq(tool_error_info(name="N", code="C").reason, None)
  assert_eq(tool_failure(message="m").info, None)

  assert_eq(pre_decision_allow(), Allow)
  assert_eq(pre_decision_ask(), Ask(None, None))
  match
    post_decision_accept_content([@llm.Text({ text: "c", })], additional_contexts=[]) {
    Accept(content, value, contexts) => {
      assert_eq(content.map(fn(blocks) { blocks.length() }), Some(1))
      assert_eq(value, None)
      assert_eq(contexts.map(fn(entries) { entries.length() }), Some(0))
    }
    Block(_, _, _) => abort("expected an accept decision")
  }
  match post_decision_accept() {
    Accept(content, value, contexts) => {
      assert_eq(content, None)
      assert_eq(value, None)
      assert_eq(contexts, None)
    }
    Block(_, _, _) => abort("expected an accept decision")
  }
  match post_decision_accept_value(Json::number(1.0)) {
    Accept(content, value, contexts) => {
      assert_eq(content, None)
      assert_eq(value, Some(Json::number(1.0)))
      assert_eq(contexts, None)
    }
    Block(_, _, _) => abort("expected an accept decision")
  }
  match post_decision_block([], additional_contexts=[]) {
    Accept(_, _, _) => abort("expected a block decision")
    Block(feedback, info, contexts) => {
      assert_eq(info, None)
      assert_eq(feedback.length(), 0)
      assert_eq(contexts.map(fn(entries) { entries.length() }), Some(0))
    }
  }
}

///|
test "with_meta replaces only the meta on either arm" {
  let success = tool_execution_success(
    value=Json::string("v"),
    content=[],
    meta=wb_object("old"),
  )
  assert_eq(success.with_meta(None).meta(), None)
  assert_eq(
    success.with_meta(Some(wb_object("new"))).meta(),
    Some(wb_object("new")),
  )
  assert_eq(success.with_meta(None).value(), Some(Json::string("v")))

  let failure = tool_execution_failure(error=tool_failure(message="m"), content=[])
  assert_eq(failure.meta(), None)
  assert_eq(
    failure.with_meta(Some(wb_object("new"))).meta(),
    Some(wb_object("new")),
  )
  assert_true(failure.with_meta(Some(wb_object("new"))).is_error())
}

///|
test "a waterfall and a result fan-out dispose each registration exactly once" {
  let waterfall : PreExecuteWaterfall[Unit] = ToolWaterfall::new(
    pre_execute_event,
  )
  let owner : @cordis.Context[Unit] = @cordis.Context::new()
  let dispose = waterfall.on(fn(_exec, _next) { Allow }, owner)
  assert_true(dispose())
  // A second disposal names a registration that is already gone.
  assert_false(dispose())

  let bus : ResultBus[Unit] = ResultBus::new(result_event)
  let dispose_result = bus.on(fn(_exec, _result) { () }, owner)
  assert_true(dispose_result())
  assert_false(dispose_result())

  // Prepending and filtering are separate registrations with separate names.
  let prepended = waterfall.on(
    fn(_exec, _next) { Allow },
    owner,
    prepend=true,
    global=true,
  )
  assert_true(prepended())
}

///|
test "a dispatch whose carrier names another subject is rejected, not silently misrouted (scope/invariant.ts:18)" {
  let waterfall : PreExecuteWaterfall[Unit] = ToolWaterfall::new(
    pre_execute_event,
  )
  let owner : @cordis.Context[Unit] = @cordis.Context::new()
  let _ = waterfall.on(fn(_exec, _next) { Allow }, owner)
  let named = @scope.ScopeKey::new()
  let other = @scope.ScopeKey::new()
  // The carrier is keyed to `named`; the payload's subject is `other`.
  let carrier = @scope.scope_target(None, Some(named))
  let rejection = try {
    let _ = waterfall.dispatch(carrier, wb_execution("t"), Some(other), fn() {
      Allow
    })
    "accepted"
  } catch {
    error => execution_error_message(error)
  }
  assert_eq(
    rejection, "\"tools/pre-execute\" was dispatched with a scope carrier keyed to a DIFFERENT subject than its arguments name — the carrier key and the event's subject must be the same object",
  )

  // The matching subject dispatches normally.
  let accepted = waterfall.dispatch(carrier, wb_execution("t"), Some(named), fn() {
    Allow
  })
  assert_eq(accepted, Allow)

  let bus : ResultBus[Unit] = ResultBus::new(result_event)
  let outcome = tool_execution_success(value=Json::null(), content=[])
  assert_true(
    bus.dispatch(carrier, Some(other), wb_execution("t"), outcome, fn(_error) {
      ()
    })
    is Err(_),
  )
  assert_true(
    bus.dispatch(carrier, Some(named), wb_execution("t"), outcome, fn(_error) {
      ()
    })
    is Ok(_),
  )
}

///|
test "a global registration is admitted by a carrier that would not route to its owner (system-prompt/waterfall.mbt:135)" {
  let waterfall : PreExecuteWaterfall[Unit] = ToolWaterfall::new(
    pre_execute_event,
  )
  let base : @cordis.Context[Unit] = @cordis.Context::new()
  // The owner lives in a DIFFERENT scope than the carrier is keyed to, so the
  // routing filter alone would exclude it.
  let owner = match @scope.create_scope(base, @scope.ScopeKey::new()) {
    Ok(scope) => scope.ctx()
    Err(_) => abort("expected the scope to mount")
  }
  let carrier_key = @scope.ScopeKey::new()
  let carrier = @scope.scope_target(None, Some(carrier_key))

  let scoped : Array[String] = []
  let _ = waterfall.on(
    fn(_exec, _next) {
      scoped.push("scoped")
      Allow
    },
    owner,
  )
  let _ = waterfall.dispatch(carrier, wb_execution("t"), Some(carrier_key), fn() {
    Allow
  })
  assert_eq(scoped, [])

  let seen : Array[String] = []
  let _ = waterfall.on(
    fn(_exec, _next) {
      seen.push("global")
      Allow
    },
    owner,
    global=true,
  )
  let _ = waterfall.dispatch(carrier, wb_execution("t"), Some(carrier_key), fn() {
    Allow
  })
  assert_eq(seen, ["global"])
}

///|
test "a prepended result observer runs ahead of an older registration (index.ts:191)" {
  let bus : ResultBus[Unit] = ResultBus::new(result_event)
  let owner : @cordis.Context[Unit] = @cordis.Context::new()
  let order : Array[String] = []
  let _ = bus.on(fn(_exec, _result) { order.push("first") }, owner)
  let _ = bus.on(
    fn(_exec, _result) { order.push("prepended") },
    owner,
    prepend=true,
  )
  let _ = bus.on(fn(_exec, _result) { order.push("last") }, owner)
  let outcome = tool_execution_success(value=Json::null(), content=[])
  assert_eq(
    bus.dispatch(
      @scope.scope_target(None, None),
      None,
      wb_execution("t"),
      outcome,
      fn(_error) { () },
    ),
    Ok(()),
  )
  assert_eq(order, ["prepended", "first", "last"])
}

///|
test "the remaining error-message arms and non-text feedback kinds render as declared" {
  assert_eq(
    execution_error_message(ToolArgsError(["missing x"])),
    ToolArgsError::message(ToolArgsError(["missing x"])),
  )
  // Each non-text block names itself in the joined feedback.
  assert_eq(
    failure_message_from_content([
      @llm.Image({
        attachment: {
          attachment_id: "img",
          media_type: @llm.Png,
          bytes: 1,
          width: 1,
          height: 1,
          name: None,
          original_dimensions: None,
        },
        offloaded: false,
      }),
    ]),
    "[image content]",
  )
  assert_eq(
    failure_message_from_content([@llm.ToolAddition("historical-tool")]),
    "[tool-addition content]",
  )
  assert_eq(
    failure_message_from_content([@llm.ToolRemoval("historical-tool")]),
    "[tool-removal content]",
  )
  assert_eq(
    failure_message_from_content([
      @llm.File({
        attachment: { attachment_id: "f", name: "a.txt", bytes: 1, },
      }),
    ]),
    "[file content]",
  )
}

///|
test "the JSON-schema arm and the tool-call feedback kind render as declared" {
  assert_eq(
    execution_error_message(JsonSchemaError(["bad type"])),
    JsonSchemaError::message(JsonSchemaError(["bad type"])),
  )
  assert_eq(
    failure_message_from_content([
      @llm.ToolCall({ id: @llm.tool_call_id("c"), name: "t", arguments: "{}", }),
    ]),
    "[tool-call content]",
  )
}

///|
test "an unrecognized suberror falls back to its own rendering (index.ts:610)" {
  // The TS fallback is `String(error)`; the port renders the suberror, and
  // gives it no structured identity — `instanceof HarnessError` would say the
  // same in TS, because `CodeRunFailedError` is not ported into that hierarchy.
  let unlisted : Error = code_run_failed_error("program died")
  assert_eq(execution_error_message(unlisted), unlisted.to_string())
  assert_eq(execution_error_info(unlisted), None)
}
