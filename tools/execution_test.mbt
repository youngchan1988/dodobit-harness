// Blackbox cases for the tool execution pipeline.
//
// Each name carries the `deepseek-harness` spec line it comes from, per the
// repository convention. `tools.spec.ts` is organised one `describe` per
// pipeline stage and decision, so these cases follow that order: dispatch and
// the output contract, the pre-execute gate, approval routing, post-execute and
// finalization, waterfall composition, and the around-dispatch semantics.
// `scoped.spec.ts`'s execution block follows under its own heading.
//
// Cases the port deletes — cancellation, result-object identity, and inputs a
// `Json`-typed field cannot express — are enumerated in `execution.mbt`'s file
// header (and repeated in the stage-9 delivery note) rather than quietly
// dropped. Nothing here is renamed away from its source line.

///|
/// The `text` member of one object value, or `""`.
fn object_text(value : Json) -> String {
  match value {
    Json::Object(fields) =>
      match fields.get("text") {
        Some(inner) => json_text(inner)
        None => ""
      }
    _ => ""
  }
}

// ---- dispatch and the output contract (tools.spec.ts:90-671) ----

///|
test "executes a tool and returns its content (tools.spec.ts:90)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let mut observed : @tools.ToolExecutionResult? = None
  let _ = runtime.register_result(fn(_exec, result) { observed = Some(result) })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_false(result.is_error())
  assert_eq(result.value(), Some(jstr("hi")))
  assert_eq(result_texts(result), ["hi"])
  // `toEqual` in the spec is exact: neither `meta` nor `additionalContexts`
  // may be present on a plain success.
  assert_eq(result.meta(), None)
  assert_eq(result.additional_contexts(), None)
  match observed {
    Some(seen) => {
      assert_eq(seen.is_error(), false)
      assert_eq(seen.value(), Some(jstr("hi")))
      assert_eq(result_texts(seen), ["hi"])
    }
    None => abort("expected the tools/result observer to run")
  }
}

///|
test "projects presentation metadata from the canonical value (tools.spec.ts:100)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let definition = @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "meta-tool",
    description: "meta-tool",
    parameters: jobj({}),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, _value) { [text("ok")] },
      presentation_meta: Some(fn(_args, _value) {
        jobj({
          "diffs": jarr([
            jobj({
              "path": jstr("a"),
              "oldText": Json::null(),
              "newText": jstr("x"),
            }),
          ]),
        })
      }),
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { jstr("ok") },
  })
  let _ = expect_ok(runtime.register(definition))
  let result = runtime.execute(execute_input("c1", "meta-tool", jobj({})))
  assert_false(result.is_error())
  assert_eq(result.value(), Some(jstr("ok")))
  assert_eq(result_texts(result), ["ok"])
  match result.meta() {
    Some(meta) =>
      assert_true(
        meta is Json::Object(fields) && fields.get("diffs") is Some(_),
      )
    None => abort("expected the presentation projector to produce meta")
  }
}

///|
test "omits meta when no presentation projector is declared (tools.spec.ts:122)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(string_tool("no-meta-tool", reply="ok")))
  let result = runtime.execute(execute_input("c1", "no-meta-tool", jobj({})))
  assert_eq(result.value(), Some(jstr("ok")))
  assert_eq(result_texts(result), ["ok"])
  assert_false(result.is_error())
  // `'meta' in result` is false in TS; an absent `Option` is the port's
  // spelling of the same fact.
  assert_eq(result.meta(), None)
}

///|
test "runs the captured content projector before policy and keeps later replacement authoritative (tools.spec.ts:104)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let definition = @tools.define_tool({
    defer_loading: false,
    project_content: Some(fn(_exec, _result) -> Array[@llm.ContentBlock]? {
      Some([text("prepared")])
    }),
    name: "projected",
    description: "projected result",
    parameters: jobj({}),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, _value) { [text("fallback")] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { jstr("canonical") },
  })
  let _ = expect_ok(runtime.register(definition))
  let seen_by_policy : Array[String] = []
  let _ = runtime.register_post_execute(fn(
    payload,
    next,
  ) -> @tools.PostToolDecision raise Error {
    let (_, result) = payload
    for text in result_texts(result) {
      seen_by_policy.push(text)
    }
    let _ = next()
    @tools.post_decision_accept_content([text("policy result")])
  })
  // The projector is a host callback; the model-facing schema is an allowlist,
  // so a `ToolSchema` cannot carry it (in TS the key probe pins the same fact).
  let schemas = runtime.schemas()
  assert_eq(schemas.length(), 1)
  assert_eq(schemas[0].name, "projected")
  let result = runtime.execute(
    execute_input("projection", "projected", jobj({})),
  )
  // Post-execute observed the PROJECTED content, not the renderer's fallback:
  // the projection step runs before policy. Its own replacement then wins.
  //
  // The TS case also rewrites `definition.projectContent` from a pre-execute
  // listener to prove the CALL captured the first projector. A `ToolDefinition`
  // is an immutable value here and the record is taken before policy runs, so
  // that rewrite has no spelling; what the capture means observably — the
  // running call uses the projector it started with — is what this pins.
  assert_eq(seen_by_policy, ["prepared"])
  assert_eq(result_texts(result), ["policy result"])
  assert_false(result.is_error())
  // Replacing content leaves the canonical value alone.
  assert_eq(result.value(), Some(jstr("canonical")))
}

///|
test "normalizes a throwing content projector without running post-execute (tools.spec.ts:131)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let mut post_calls = 0
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: Some(fn(
          _exec,
          _result,
        ) -> Array[@llm.ContentBlock]? raise Error {
          raise Failure("projection failed")
        }),
        name: "projector-throws",
        description: "projector throws",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, _value) { [text("unused")] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { jstr("value") },
      }),
    ),
  )
  let _ = runtime.register_post_execute(fn(
    _payload,
    next,
  ) -> @tools.PostToolDecision raise Error {
    post_calls = post_calls + 1
    next()
  })
  let result = runtime.execute(
    execute_input("projection-error", "projector-throws", jobj({})),
  )
  // A raising projector is contained as the call's final error, and policy
  // never observes the call: no post-execute decision can undo it.
  assert_true(result.is_error())
  assert_true(result_text(result).contains("projection failed"))
  assert_eq(post_calls, 0)
}

///|
test "rejects schema-mismatched body values before post-execute (tools.spec.ts:241)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let mut post_saw_success = true
  let _ = runtime.register_post_execute(fn(payload, _next) {
    match payload {
      (_, result) => post_saw_success = !result.is_error()
    }
    @tools.post_decision_accept()
  })
  let definition = @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "number-tool",
    description: "number-tool",
    parameters: jobj({}),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, _value) { [text("unused")] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { jnum(42) },
  })
  let _ = expect_ok(runtime.register(definition))
  let result = runtime.execute(execute_input("c1", "number-tool", jobj({})))
  assert_true(result.is_error())
  assert_true(has_error_info(result, "ToolOutputError", "INVALID_TOOL_OUTPUT"))
  assert_true(result_text(result).contains("must be a string"))
  // The rejection lands before post-execute: the veto stage runs, but over the
  // already-failed result rather than over the off-contract value.
  assert_false(post_saw_success)
}

///|
test "keeps value/meta through content replacement and recomputes both projections after value replacement (tools.spec.ts:346)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "projected",
        description: "projected",
        parameters: jobj({}),
        output: {
          schema: jobj({
            "type": jstr("object"),
            "additionalProperties": Json::boolean(false),
            "properties": jobj({
              "text": jobj({
                "type": jstr("string"),
                "required": Json::boolean(true),
              }),
            }),
          }),
          render: fn(_args, value) { [text("render:" + object_text(value))] },
          presentation_meta: Some(fn(_args, value) {
            jobj({ "projected": jstr(object_text(value)) })
          }),
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { jobj({ "text": jstr("body") }) },
      }),
    ),
  )
  let mut replacement = 0
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    if replacement == 0 {
      @tools.post_decision_accept_content([text("policy content")])
    } else {
      @tools.post_decision_accept_value(
        jobj({ "text": jstr("policy value") }),
        additional_contexts=[context_message("value context", "test")],
      )
    }
  })
  let content = runtime.execute(execute_input("content", "projected", jobj({})))
  replacement = 1
  let value = runtime.execute(execute_input("value", "projected", jobj({})))

  // Content replacement keeps the canonical value and the body's meta.
  assert_false(content.is_error())
  assert_eq(content.value(), Some(jobj({ "text": jstr("body") })))
  assert_eq(result_texts(content), ["policy content"])
  assert_eq(content.meta(), Some(jobj({ "projected": jstr("body") })))

  // Value replacement reprojects both content and meta from the new value, and
  // carries the decision's context.
  assert_false(value.is_error())
  assert_eq(value.value(), Some(jobj({ "text": jstr("policy value") })))
  assert_eq(result_texts(value), ["render:policy value"])
  assert_eq(value.meta(), Some(jobj({ "projected": jstr("policy value") })))
  assert_eq(context_plugins(value.additional_contexts()), ["test"])
}

///|
test "fails a post-execute decision that replaces both projections or supplies an invalid value (tools.spec.ts:401)" {
  let (both_ctx, both) = mount()
  ignore(both_ctx)
  let _ = expect_ok(both.register(echo_tool()))
  let _ = both.register_post_execute(fn(_payload, _next) {
    @tools.PostToolDecision::Accept(
      Some([text("also replacement")]),
      Some(jstr("replacement")),
      None,
    )
  })
  let both_result = both.execute(
    execute_input("both", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(both_result.is_error())
  assert_eq(
    match both_result.error() {
      Some(error) => Some(error.message)
      None => None
    },
    Some(
      "tools/post-execute accept decision cannot replace both value and content",
    ),
  )

  let (invalid_ctx, invalid) = mount()
  ignore(invalid_ctx)
  let _ = expect_ok(invalid.register(echo_tool()))
  let _ = invalid.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_accept_value(jnum(1))
  })
  let invalid_result = invalid.execute(
    execute_input("invalid", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(
    has_error_info(invalid_result, "ToolOutputError", "INVALID_TOOL_OUTPUT"),
  )
  assert_eq(invalid_result.value(), None)
}

///|
test "turns a post-execute block into a valueless failure (tools.spec.ts:423)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([text("blocked by policy")])
  })
  let result = runtime.execute(
    execute_input("block", "echo", jobj({ "text": jstr("secret") })),
  )
  assert_true(result.is_error())
  assert_eq(
    match result.error() {
      Some(error) => Some(error.message)
      None => None
    },
    Some("blocked by policy"),
  )
  assert_eq(result_texts(result), ["blocked by policy"])
  assert_eq(result.value(), None)
}

///|
test "derives a stable failure message from non-text or empty block feedback (tools.spec.ts:453)" {
  let (empty_ctx, empty) = mount()
  ignore(empty_ctx)
  let _ = expect_ok(empty.register(echo_tool()))
  let _ = empty.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([])
  })
  let empty_result = empty.execute(
    execute_input("empty", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_eq(
    match empty_result.error() {
      Some(error) => Some(error.message)
      None => None
    },
    Some("tool result blocked by post-execute policy"),
  )

  let (reasoning_ctx, reasoning) = mount()
  ignore(reasoning_ctx)
  let _ = expect_ok(reasoning.register(echo_tool()))
  let _ = reasoning.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([@llm.Reasoning({ text: "private rationale", })])
  })
  let reasoning_result = reasoning.execute(
    execute_input("reasoning", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_eq(
    match reasoning_result.error() {
      Some(error) => Some(error.message)
      None => None
    },
    Some("[reasoning content]"),
  )
}

///|
test "replaces a canonical value without manufacturing additional context (tools.spec.ts:440)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_accept_value(jstr("replacement"))
  })
  let result = runtime.execute(
    execute_input("replace", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_false(result.is_error())
  assert_eq(result.value(), Some(jstr("replacement")))
  assert_eq(result_texts(result), ["replacement"])
  // Exact equality in the spec proves the decision did not attach a context.
  assert_eq(result.additional_contexts(), None)
}

///|
test "rejects value replacement on a failed dispatch (tools.spec.ts:480)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "boom",
        description: "boom",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, _value) { [text("unused")] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) -> Json raise Error {
          raise Failure("exploded")
        },
      }),
    ),
  )
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_accept_value(jstr("replacement"))
  })
  let result = runtime.execute(execute_input("failed", "boom", jobj({})))
  assert_eq(
    match result.error() {
      Some(error) => Some(error.message)
      None => None
    },
    Some("tools/post-execute cannot replace the value of a failed result"),
  )
}

///|
test "fails value replacement when the owning tool disappears before post-policy resolves (tools.spec.ts:496)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let unregister = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    unregister()
    @tools.post_decision_accept_value(jstr("replacement"))
  })
  let result = runtime.execute(
    execute_input("gone", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_true(has_error_info(result, "ToolNotFoundError", "UNKNOWN_TOOL"))
  assert_eq(
    match result.error() {
      Some(error) => Some(error.message)
      None => None
    },
    Some("unknown tool \"echo\""),
  )
}

// ---- the pre-execute gate (tools.spec.ts:680-723) ----

///|
/// An approval channel that records every request and answers with `outcome`.
fn recording_approval(
  outcome : @tools.ApprovalOutcome,
  seen : Array[@tools.ApprovalRequest],
) -> @tools.ApprovalService {
  @tools.approval_service(fn(request) {
    seen.push(request)
    outcome
  })
}

///|
test "lets a tools/pre-execute listener deny a call (permission pattern) (tools.spec.ts:680)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_deny("denied by policy", info={
      name: "AutoReviewDeniedError",
      code: "AUTO_REVIEW_DENIED",
      reason: Some(" raw\nreason "),
    })
  })
  let mut post_saw_denial = false
  let _ = runtime.register_post_execute(fn(payload, _next) {
    match payload {
      (_, result) => post_saw_denial = result.is_error()
    }
    @tools.post_decision_accept()
  })
  let result = runtime.execute(
    execute_input("denied", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: denied by policy"])
  match result.error() {
    Some(error) => {
      assert_eq(error.message, "denied by policy")
      match error.info {
        Some(info) => {
          assert_eq(info.name, "AutoReviewDeniedError")
          assert_eq(info.code, "AUTO_REVIEW_DENIED")
          assert_eq(info.reason, Some(" raw\nreason "))
        }
        None => abort("expected the denial identity to ride the failure")
      }
    }
    None => abort("expected a failure")
  }
  // A denial is a `post-result`, so the veto stage still observes it.
  assert_true(post_saw_denial)
}

///|
test "an ask decision degrades to deny when no approval seam is mounted (tools.spec.ts:711)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask(reason="needs approval")
  })
  let result = runtime.execute(
    execute_input("ask", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: needs approval"])
}

///|
test "an ask decision with no reason degrades to deny with a default message (tools.spec.ts:723)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask()
  })
  let result = runtime.execute(
    execute_input("ask", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), [
    "Error: tool \"echo\" requires approval (not yet supported)",
  ])
  assert_true(
    has_error_info(result, @tools.APPROVAL_ERROR_NAME, "APPROVAL_UNAVAILABLE"),
  )
}

///|
test "records ToolContextUnavailableError thrown by a tool body (tools.spec.ts:796)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let definition = @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "needs-agent",
    description: "needs-agent",
    parameters: jobj({}),
    output: text_output(jobj({ "type": jstr("null") })),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) -> Json raise Error {
      raise @tools.tool_context_unavailable_error(
        "needs-agent requires a calling agent",
      )
    },
  })
  let _ = expect_ok(runtime.register(definition))
  let result = runtime.execute(
    execute_input("needs-agent", "needs-agent", jobj({})),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), [
    "Error: needs-agent requires a calling agent",
  ])
  assert_true(
    has_error_info(
      result, "ToolContextUnavailableError", "TOOL_CONTEXT_UNAVAILABLE",
    ),
  )
}

// ---- ask routing through the approval channel (tools.spec.ts:755-856) ----

///|
test "dispatches the tool when the answerer grants allowed-once, forwarding the ask fields (tools.spec.ts:755)" {
  let seen : Array[@tools.ApprovalRequest] = []
  let (_ctx, runtime) = mount(
    approval=recording_approval(@tools.AllowedOnce, seen),
  )
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask(
      reason="hook wants a human",
      display_reason=@tools.localized_text("Approve running echo?", locales={
        "zh-CN": "允许执行 echo？",
      }),
    )
  })
  let agent = @scope.ScopeKey::new()
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") }), agent~),
  )
  assert_false(result.is_error())
  assert_eq(result_texts(result), ["hi"])
  assert_eq(seen.length(), 1)
  match seen.get(0) {
    Some(request) => {
      assert_eq(request.tool_name, "echo")
      assert_eq(request.call_id, @llm.tool_call_id("c1"))
      assert_eq(request.reason, Some("hook wants a human"))
      // 0.2.1's `displayReason` rides the ask through to the approval request
      // unchanged: the audited `reason` stays raw, the UI text stays localized.
      assert_eq(
        request.display_reason,
        Some(
          @tools.localized_text("Approve running echo?", locales={
            "zh-CN": "允许执行 echo？",
          }),
        ),
      )
      assert_eq(request.agent, agent)
    }
    None => abort("expected the ask to reach the approval channel")
  }
}

///|
test "denies with the user-rejection reason on rejected (tools.spec.ts:777)" {
  let seen : Array[@tools.ApprovalRequest] = []
  let (_ctx, runtime) = mount(
    approval=recording_approval(@tools.Rejected, seen),
  )
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask(reason="hook wants a human")
  })
  let result = runtime.execute(
    execute_input(
      "c1",
      "echo",
      jobj({ "text": jstr("hi") }),
      agent=@scope.ScopeKey::new(),
    ),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: the user rejected tool \"echo\""])
  assert_true(
    has_error_info(result, @tools.APPROVAL_ERROR_NAME, "APPROVAL_REJECTED"),
  )
  let _ = seen
}

///|
test "denies with the cancellation reason on cancelled (tools.spec.ts:787)" {
  let seen : Array[@tools.ApprovalRequest] = []
  let (_ctx, runtime) = mount(
    approval=recording_approval(@tools.Cancelled, seen),
  )
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask(reason="hook wants a human")
  })
  let result = runtime.execute(
    execute_input(
      "c1",
      "echo",
      jobj({ "text": jstr("hi") }),
      agent=@scope.ScopeKey::new(),
    ),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), [
    "Error: approval for tool \"echo\" was cancelled",
  ])
  assert_true(
    has_error_info(result, @tools.APPROVAL_ERROR_NAME, "APPROVAL_CANCELLED"),
  )
  let _ = seen
}

///|
test "denies with the no-channel reason when the seam is mounted but nobody answers (tools.spec.ts:832)" {
  let seen : Array[@tools.ApprovalRequest] = []
  let (_ctx, runtime) = mount(
    approval=recording_approval(@tools.Unavailable, seen),
  )
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask(reason="hook wants a human")
  })
  let result = runtime.execute(
    execute_input(
      "c1",
      "echo",
      jobj({ "text": jstr("hi") }),
      agent=@scope.ScopeKey::new(),
    ),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), [
    "Error: tool \"echo\" requires approval, but no approval channel is available",
  ])
  assert_true(
    has_error_info(result, @tools.APPROVAL_ERROR_NAME, "APPROVAL_UNAVAILABLE"),
  )
  let _ = seen
}

///|
test "denies an agent-less execution without asking — nothing to route or audit through (tools.spec.ts:841)" {
  let seen : Array[@tools.ApprovalRequest] = []
  let (_ctx, runtime) = mount(
    approval=recording_approval(@tools.AllowedOnce, seen),
  )
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_ask(reason="hook wants a human")
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), [
    "Error: tool \"echo\" requires approval, but the call has no agent to route it through",
  ])
  assert_true(
    has_error_info(result, @tools.APPROVAL_ERROR_NAME, "APPROVAL_UNAVAILABLE"),
  )
  assert_eq(seen.length(), 0)
}

// ---- post-execute decisions (tools.spec.ts:872-964) ----

///|
test "a tools/post-execute listener can replace the result content (accept) (tools.spec.ts:872)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_accept_content([text("rewritten")])
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_false(result.is_error())
  assert_eq(result_texts(result), ["rewritten"])
}

///|
test "a tools/post-execute block turns the call into an isError with corrective feedback (tools.spec.ts:884)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([text("output rejected: try again")])
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["output rejected: try again"])
  // A block without an identity records none, exactly as before 0.2.2.
  match result.error() {
    Some(failure) => {
      assert_eq(failure.info, None)
      assert_eq(failure.message, "output rejected: try again")
    }
    None => abort("expected the block to produce a failure")
  }
}

///|
test "records the structured identity of a post-execute block (tools.spec.ts:572)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block(
      [text("blocked by hook")],
      info=@tools.tool_error_info(name="HookBlockedError", code="HOOK_BLOCKED"),
    )
  })
  let result = runtime.execute(
    execute_input("c1", "block-info", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["blocked by hook"])
  assert_true(has_error_info(result, "HookBlockedError", "HOOK_BLOCKED"))
}

///|
test "a block decision can ALSO attach additionalContexts (tools.spec.ts:945)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([text("rejected")], additional_contexts=[
      context_message("why it was rejected", "test"),
    ])
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["rejected"])
  match result.additional_contexts() {
    Some(contexts) =>
      assert_eq(content_texts(contexts[0].content), ["why it was rejected"])
    None => abort("expected the block decision's context to ride the result")
  }
}

///|
test "post-execute additionalContexts ride on the result for the loop to buffer (tools.spec.ts:964)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_accept_content([text("hi")], additional_contexts=[
      context_message("fyi", "test"),
    ])
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_false(result.is_error())
  assert_eq(context_plugins(result.additional_contexts()), ["test"])
}

///|
test "keeps deferred contexts when a composite tool throws, but drops them when the outer call is blocked (tools.spec.ts:1028)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "throwing-composite",
        description: "throwing-composite",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, _value) { [text("unused")] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, exec) -> Json raise Error {
          (exec.defer_context)(context_message("nested", "nested"))
          raise Failure("composite exploded")
        },
      }),
    ),
  )

  // A throwing body keeps what it deferred before it threw.
  let thrown = runtime.execute(
    execute_input("throwing", "throwing-composite", jobj({})),
  )
  assert_true(thrown.is_error())
  assert_eq(context_plugins(thrown.additional_contexts()), ["nested"])

  // An outer block discards the deferred context and exposes only the
  // blocking decision's own.
  let _ = runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([text("blocked")], additional_contexts=[
      context_message("blocker", "blocker"),
    ])
  })
  let blocked = runtime.execute(
    execute_input("blocked", "throwing-composite", jobj({})),
  )
  assert_true(blocked.is_error())
  assert_eq(context_plugins(blocked.additional_contexts()), ["blocker"])
}

// ---- definition-owned content finalization (tools.spec.ts:203, 896, 926) ----

///|
/// A string tool whose definition declares one content finalizer.
fn finalizing_tool(
  name : String,
  finalize : (@tools.ToolExecution, @tools.ToolExecutionResult) -> Array[
    @llm.ContentBlock,
  ]? raise Error,
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name,
    description: name,
    parameters: jobj({}),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, _value) { [text("")] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: Some(finalize),
    execute: fn(args, _exec) { Json::string(argument_text(args)) },
  })
}

///|
test "runs the snapshotted final content transform after outer pipeline normalization (tools.spec.ts:896)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let mut saw_name = false
  let mut saw_error = false
  let _ = expect_ok(
    runtime.register(
      finalizing_tool("bounded", fn(exec, result) {
        saw_name = exec.name == "bounded"
        saw_error = result.is_error()
        Some([text("bounded failure")])
      }),
    ),
  )
  let unregister = expect_ok(runtime.register(echo_tool()))
  // The gate disposes the registration and then fails, so the snapshot — not a
  // re-registration — is what the transform runs against.
  let _ = runtime.register_pre_execute(fn(exec, _next) {
    if exec.name == "bounded" {
      unregister()
      @tools.pre_decision_deny(
        "policy failed",
        info=@tools.tool_error_info(name="HarnessError", code="POLICY_FAILED"),
      )
    } else {
      @tools.pre_decision_allow()
    }
  })
  let result = runtime.execute(
    execute_input("bounded-call", "bounded", jobj({})),
  )
  assert_true(saw_name)
  assert_true(saw_error)
  assert_eq(result_texts(result), ["bounded failure"])
  match result.error() {
    Some(error) => {
      assert_eq(error.message, "policy failed")
      match error.info {
        Some(info) => {
          assert_eq(info.name, "HarnessError")
          assert_eq(info.code, "POLICY_FAILED")
        }
        None => abort("expected the structured error identity to survive")
      }
    }
    None => abort("expected a failure")
  }
}

///|
test "keeps the normalized content when the final content transform returns undefined (tools.spec.ts:926)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let mut finalized = 0
  let _ = expect_ok(
    runtime.register(
      finalizing_tool("echoed", fn(_exec, _result) {
        finalized = finalized + 1
        None
      }),
    ),
  )
  let result = runtime.execute(
    execute_input("c1", "echoed", jobj({ "text": jstr("") })),
  )
  assert_false(result.is_error())
  assert_eq(result_texts(result), [""])
  assert_eq(finalized, 1)
}

///|
test "normalizes a throwing final content callback without invoking it again (tools.spec.ts:203)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let mut finalize_calls = 0
  let _ = expect_ok(
    runtime.register(
      finalizing_tool("fragile", fn(
        _exec,
        _result,
      ) -> Array[@llm.ContentBlock]? raise Error {
        finalize_calls = finalize_calls + 1
        raise Failure("finalizer violated its total contract")
      }),
    ),
  )
  let result = runtime.execute(
    execute_input("c1", "fragile", jobj({ "text": jstr("ok") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), [
    "Error: finalizer violated its total contract",
  ])
  match result.error() {
    Some(error) =>
      assert_eq(error.message, "finalizer violated its total contract")
    None => abort("expected a failure")
  }
  assert_eq(finalize_calls, 1)
}

// ---- waterfall composition (tools.spec.ts:1058-1082) ----

///|
test "composes pre + post waterfalls around dispatch (sandbox-wrap pattern) (tools.spec.ts:1058)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let order : Array[String] = []
  let _ = runtime.register_pre_execute(fn(
    _exec,
    next,
  ) -> @tools.PreToolDecision raise Error {
    order.push("pre:before")
    let decision = next()
    order.push("pre:after")
    decision
  })
  let _ = runtime.register_post_execute(fn(
    _payload,
    next,
  ) -> @tools.PostToolDecision raise Error {
    order.push("post:before")
    let decision = next()
    order.push("post:after")
    decision
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_false(result.is_error())
  assert_eq(order, ["pre:before", "pre:after", "post:before", "post:after"])
}

///|
test "runs tools/execute after an allowed pre-execute, around dispatch, and before post-execute (tools.spec.ts:1082)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_content_tool_fixture({
        name: "content",
        description: "content",
        parameters: jobj({}),
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { [text("hi")] },
      }),
    ),
  )
  let order : Array[String] = []
  let _ = runtime.register_pre_execute(fn(
    _exec,
    next,
  ) -> @tools.PreToolDecision raise Error {
    order.push("pre")
    next()
  })
  let _ = runtime.register_execute(fn(
    exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    order.push("execute:before")
    if exec.name == "content" {
      order.push("dispatch")
    }
    let result = next()
    order.push("execute:after")
    result
  })
  let _ = runtime.register_post_execute(fn(
    _payload,
    next,
  ) -> @tools.PostToolDecision raise Error {
    order.push("post")
    next()
  })
  let result = runtime.execute(execute_input("c1", "content", jobj({})))
  assert_false(result.is_error())
  assert_eq(result_texts(result), ["hi"])
  assert_eq(order, [
    "pre", "execute:before", "dispatch", "execute:after", "post",
  ])
}

// ---- around-dispatch semantics (tools.spec.ts:1696-1946) ----

///|
/// A string tool that records whether its body ran and can throw on demand.
/// Source: `tools.spec.ts:1696-1730`.
fn recording_tool(
  name : String,
  ran : Array[String],
  reply? : String = "",
) -> @tools.ToolDefinition raise Error {
  let reply = if reply == "" { "ran:" + name } else { reply }
  @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name,
    description: name,
    parameters: jobj({}),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, value) { [text(json_text(value))] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) {
      ran.push(name)
      Json::string(reply)
    },
  })
}

///|
test "a pre-execute deny short-circuits before tools/execute (the seam never runs) (tools.spec.ts:1696)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let mut entered = false
  let _ = runtime.register_pre_execute(fn(_exec, _next) {
    @tools.pre_decision_deny("nope")
  })
  let _ = runtime.register_execute(fn(
    _exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    entered = true
    next()
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: nope"])
  assert_false(entered)
}

///|
test "a thrown tool is normalized to an isError result BEFORE a tools/execute listener sees next() (tools.spec.ts:1713)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "boom",
        description: "boom",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, _value) { [text("unused")] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) -> Json raise Error {
          raise @llm.harness_error("kaboom", "BOOM")
        },
      }),
    ),
  )
  let mut saw_delegated : @tools.ToolExecutionResult? = None
  let _ = runtime.register_execute(fn(
    _exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    let delegated = next()
    saw_delegated = Some(delegated)
    delegated
  })
  let result = runtime.execute(execute_input("c1", "boom", jobj({})))
  // The wrapper never sees a raw throw: the body's failure arrives as a value.
  match saw_delegated {
    Some(delegated) => {
      assert_true(delegated.is_error())
      assert_true(has_error_info(delegated, "HarnessError", "BOOM"))
    }
    None => abort("expected the wrapper to delegate")
  }
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: kaboom"])
}

///|
test "a thrown tool normalized inside tools/execute still reaches post-execute (tools.spec.ts:1761)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "exploding",
        description: "exploding",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, _value) { [text("unused")] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) -> Json raise Error {
          raise Failure("exploded")
        },
      }),
    ),
  )
  let _ = runtime.register_execute(fn(
    _exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    next()
  })
  let mut post_saw = false
  let _ = runtime.register_post_execute(fn(
    _payload,
    next,
  ) -> @tools.PostToolDecision raise Error {
    post_saw = true
    next()
  })
  let result = runtime.execute(execute_input("c1", "exploding", jobj({})))
  assert_true(post_saw)
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: exploded"])
}

///|
test "a tools/execute listener can short-circuit dispatch by returning a result without next() (tools.spec.ts:1810)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let ran : Array[String] = []
  let _ = expect_ok(runtime.register(recording_tool("never-runs", ran)))
  let _ = runtime.register_execute(fn(_exec, _next) {
    @tools.tool_execution_success(value=jstr("short-circuited"), content=[
      text("ignored authored content"),
    ])
  })
  let result = runtime.execute(execute_input("c1", "never-runs", jobj({})))
  assert_eq(ran.length(), 0)
  // The authored value is re-derived through the owning output contract, so the
  // published content is the TOOL's rendering, not the wrapper's.
  assert_eq(result_texts(result), ["short-circuited"])
}

///|
test "preserves additionalContexts supplied by an around-dispatch result (tools.spec.ts:1876)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_execute(fn(_exec, _next) {
    @tools.tool_execution_success(
      value=jstr("wrapped"),
      content=[text("wrapped")],
      additional_contexts=[context_message("from around dispatch", "test")],
    )
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_eq(result_texts(result), ["wrapped"])
  assert_eq(context_plugins(result.additional_contexts()), ["test"])
}

///|
test "normalizes wrapper-authored failure metadata and contexts (tools.spec.ts:511)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_execute(fn(_exec, _next) {
    @tools.tool_execution_failure(
      error=@tools.tool_failure(message="wrapped failure"),
      content=[text("wrapper content")],
      meta=jobj({ "wrapped": Json::boolean(true) }),
      additional_contexts=[context_message("wrapper context", "test")],
    )
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["wrapper content"])
  assert_eq(result.meta(), Some(jobj({ "wrapped": Json::boolean(true) })))
  assert_eq(context_plugins(result.additional_contexts()), ["test"])
  match result.error() {
    Some(error) => assert_eq(error.message, "wrapped failure")
    None => abort("expected the wrapper's failure to survive normalization")
  }
}

///|
test "revalidates a cached canonical result returned from a different dispatch (tools.spec.ts:1827)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(string_tool("string-output", reply="cached")),
  )
  let body_ran : Array[String] = []
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "object-output",
        description: "object-output",
        parameters: jobj({}),
        output: {
          schema: jobj({
            "type": jstr("object"),
            "additionalProperties": Json::boolean(false),
            "properties": jobj({
              "ok": jobj({
                "type": jstr("boolean"),
                "required": Json::boolean(true),
              }),
            }),
          }),
          render: fn(_args, value) {
            [
              text(
                match value {
                  Json::Object(fields) =>
                    match fields.get("ok") {
                      Some(Json::True) => "true"
                      _ => "false"
                    }
                  _ => "false"
                },
              ),
            ]
          },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) {
          body_ran.push("object-output")
          jobj({ "ok": Json::boolean(true) })
        },
      }),
    ),
  )
  let mut cached : @tools.ToolExecutionResult? = None
  let _ = runtime.register_execute(fn(
    exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    if exec.name == "string-output" {
      let result = next()
      cached = Some(result)
      result
    } else if exec.name == "object-output" {
      match cached {
        Some(result) => result
        None => abort("expected the first dispatch result to be cached")
      }
    } else {
      next()
    }
  })
  let first = runtime.execute(
    execute_input("cached-first", "string-output", jobj({})),
  )
  let second = runtime.execute(
    execute_input("cached-second", "object-output", jobj({})),
  )
  assert_eq(first.value(), Some(jstr("cached")))
  assert_eq(body_ran.length(), 0)
  // The cached value belongs to another dispatch, so it is re-derived against
  // THIS tool's output contract — and a string is not that tool's object.
  assert_true(second.is_error())
  assert_true(has_error_info(second, "ToolOutputError", "INVALID_TOOL_OUTPUT"))
}

///|
test "fails wrapper-authored success normalization when the owning tool disappears (tools.spec.ts:539)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let unregister = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_execute(fn(_exec, _next) {
    unregister()
    @tools.tool_execution_success(value=jstr("replacement"), content=[])
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  match result.error() {
    Some(error) => {
      assert_eq(error.message, "unknown tool \"echo\"")
      match error.info {
        Some(info) => {
          assert_eq(info.name, "ToolNotFoundError")
          assert_eq(info.code, "UNKNOWN_TOOL")
        }
        None => abort("expected the unknown-tool identity")
      }
    }
    None => abort("expected a failure")
  }
}

///|
test "returns an isError result when a tools/execute listener throws (tools.spec.ts:1901)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_execute(fn(
    _exec,
    _next,
  ) -> @tools.ToolExecutionResult raise Error {
    raise Failure("wrapper broke")
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: wrapper broke"])
}

///|
test "returns an isError result when a tools/pre-execute listener throws (tools.spec.ts:1914)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(
    _exec,
    _next,
  ) -> @tools.PreToolDecision raise Error {
    raise Failure("permission hook broke")
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: permission hook broke"])
}

///|
test "preserves structured error info when a tools/pre-execute listener throws HarnessError (tools.spec.ts:1946)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_pre_execute(fn(
    _exec,
    _next,
  ) -> @tools.PreToolDecision raise Error {
    raise @llm.harness_error("denied", "DENIED")
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  match result.error() {
    Some(error) => {
      assert_eq(error.message, "denied")
      match error.info {
        Some(info) => {
          assert_eq(info.name, "HarnessError")
          assert_eq(info.code, "DENIED")
        }
        None => abort("expected the HarnessError identity")
      }
    }
    None => abort("expected a failure")
  }
}

///|
test "returns an isError result when a tools/post-execute listener throws (tools.spec.ts:1930)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(echo_tool()))
  let _ = runtime.register_post_execute(fn(
    _payload,
    _next,
  ) -> @tools.PostToolDecision raise Error {
    raise Failure("post hook broke")
  })
  let result = runtime.execute(
    execute_input("c1", "echo", jobj({ "text": jstr("hi") })),
  )
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: post hook broke"])
}

// ---- unknown tools and the error vocabulary (tools.spec.ts:624-671) ----

///|
test "returns isError results for unknown tools and throwing tools (tools.spec.ts:624)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let unknown = runtime.execute(execute_input("c1", "nope", jobj({})))
  assert_true(unknown.is_error())
  assert_eq(result_texts(unknown), ["Error: unknown tool \"nope\""])
  match unknown.error() {
    Some(error) => {
      assert_eq(error.message, "unknown tool \"nope\"")
      match error.info {
        Some(info) => {
          assert_eq(info.name, "ToolNotFoundError")
          assert_eq(info.code, "UNKNOWN_TOOL")
        }
        None => abort("expected the unknown-tool identity")
      }
    }
    None => abort("expected a failure")
  }

  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "boom",
        description: "boom",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, _value) { [text("unused")] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) -> Json raise Error {
          raise Failure("exploded")
        },
      }),
    ),
  )
  let thrown = runtime.execute(execute_input("c2", "boom", jobj({})))
  assert_true(thrown.is_error())
  assert_eq(result_texts(thrown), ["Error: exploded"])
}

///|
test "ToolNotFoundError carries a stable message and code (tools.spec.ts:671)" {
  let plain = @tools.tool_not_found_error("ghost")
  assert_eq(@tools.ToolNotFoundError::name(plain), "ToolNotFoundError")
  assert_eq(@tools.ToolNotFoundError::code(plain), "UNKNOWN_TOOL")
  assert_eq(@tools.ToolNotFoundError::message(plain), "unknown tool \"ghost\"")
  let reachable = @tools.tool_not_found_error(
    "hidden",
    reachable_from="call it from run_code",
  )
  assert_eq(
    @tools.ToolNotFoundError::message(reachable),
    "unknown tool \"hidden\": call it from run_code",
  )
}

///|
test "projects presentation metadata for native and nested composite dispatches (tools.spec.ts:619)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "meta-tool",
        description: "meta-tool",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, value) { [text(json_text(value))] },
          presentation_meta: Some(fn(_args, _value) {
            jobj({ "card": Json::boolean(true) })
          }),
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { jstr("") },
      }),
    ),
  )
  let direct = runtime.execute(execute_input("direct", "meta-tool", jobj({})))
  assert_eq(direct.meta(), Some(jobj({ "card": Json::boolean(true) })))

  let nested = runtime.execute(
    execute_input("nested", "meta-tool", jobj({}), parent=runtime.mint_token()),
  )
  assert_eq(nested.value(), Some(jstr("")))
  // 0.2.1 removed the top-level-only gate on meta: a nested composite dispatch
  // carries the same replayable projection as a native call.
  assert_eq(nested.meta(), Some(jobj({ "card": Json::boolean(true) })))
}

// ---- context ferrying and nested conclusions (tools.spec.ts:977, 574) ----

///|
test "preserves tool-deferred, execute-wrapper, and post-execute contexts in order (tools.spec.ts:977)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "composite",
        description: "composite",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, value) { [text(json_text(value))] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, exec) {
          (exec.defer_context)(context_message("nested-1", "nested-1"))
          (exec.defer_context)(context_message("nested-2", "nested-2"))
          jstr("ok")
        },
      }),
    ),
  )
  let _ = runtime.register_execute(fn(
    _exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    next().with_contexts(Some([context_message("wrapper", "wrapper")]))
  })
  let _ = runtime.register_post_execute(fn(payload, _next) {
    match payload {
      (_, result) =>
        @tools.post_decision_accept_content(result.content(), additional_contexts=[
          context_message("post", "post"),
        ])
    }
  })
  let result = runtime.execute(execute_input("c1", "composite", jobj({})))
  assert_eq(result_texts(result), ["ok"])
  assert_eq(context_plugins(result.additional_contexts()), [
    "nested-1", "nested-2", "wrapper", "post",
  ])
}

///|
test "carries a nested conclusion on the nested result for its composite to forward (tools.spec.ts:574)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "terminal-nested",
        description: "terminal-nested",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, value) { [text(json_text(value))] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, exec) {
          (exec.conclude_turn)()
          jstr("done")
        },
      }),
    ),
  )
  let mut veto = true
  let stop_veto = runtime.register_post_execute(fn(payload, _next) {
    match payload {
      (exec, _result) =>
        if veto && exec.name == "terminal-nested" {
          @tools.post_decision_block([text("nested veto")])
        } else {
          @tools.post_decision_accept()
        }
    }
  })
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "composite",
        description: "composite",
        parameters: jobj({}),
        output: {
          schema: jobj({ "type": jstr("string") }),
          render: fn(_args, value) { [text(json_text(value))] },
          presentation_meta: None,
        },
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, exec) {
          let nested = runtime.execute(
            execute_input(
              "nested",
              "terminal-nested",
              jobj({}),
              parent=exec.token,
            ),
          )
          // Only an authoritative nested SUCCESS may conclude the enclosing call.
          if nested.concludes_turn() {
            (exec.conclude_turn)()
          }
          jstr("composite")
        },
      }),
    ),
  )

  let recovered = runtime.execute(
    execute_input("recovered", "composite", jobj({})),
  )
  assert_false(recovered.is_error())
  assert_false(recovered.concludes_turn())

  let _ = stop_veto()
  veto = false
  let concluded = runtime.execute(
    execute_input("concluded", "composite", jobj({})),
  )
  assert_false(concluded.is_error())
  assert_true(concluded.concludes_turn())
}

// ---- scoped execution dispatch (scoped.spec.ts:70-677) ----

///|
/// The registry as its scope's holders reach it.
fn scope_tools(
  scope : @scope.Scope[TestService],
) -> @tools.ToolRuntime[TestService] {
  tools_of(scope.ctx())
}

///|
test "files a scoped tool in its layer: visible/executable for that scope only (scoped.spec.ts:70)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let _ = expect_ok(
    scope_tools(scope).register(string_tool("mine", reply="ran:mine")),
  )
  assert_eq(run_call(runtime, "mine", agent=key), "ran:mine")
  // An out-of-view and a subject-less call both see the name as nonexistent.
  assert_eq(
    run_call(runtime, "mine", agent=@scope.ScopeKey::new()),
    "Error: unknown tool \"mine\"",
  )
  assert_eq(run_call(runtime, "mine"), "Error: unknown tool \"mine\"")
}

///|
test "an agent.ctx pre-execute listener gates only its own agent (and never subject-less calls) (scoped.spec.ts:266)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let _ = expect_ok(runtime.register(string_tool("t")))
  let seen : Array[String] = []
  let _ = scope_tools(scope).register_pre_execute(fn(exec, _next) {
    match exec.agent {
      Some(_) => seen.push("seen")
      None => ()
    }
    @tools.pre_decision_deny("scoped veto")
  })
  assert_eq(run_call(runtime, "t", agent=key), "Error: scoped veto")
  assert_eq(run_call(runtime, "t", agent=@scope.ScopeKey::new()), "ran:t")
  assert_eq(run_call(runtime, "t"), "ran:t")
  assert_eq(seen.length(), 1)
}

///|
test "applies scoped guards after pre-execute and unwinds duplicate registrations independently (scoped.spec.ts:284)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let body_calls : Array[String] = []
  let _ = expect_ok(runtime.register(recording_tool("t", body_calls)))
  let scoped = scope_tools(scope)
  let lift_first = expect_ok(
    scoped.register_guard(fn(_exec) {
      Some(@tools.tool_guard_denial("terminal policy"))
    }),
  )
  let _ = expect_ok(
    scoped.register_guard(fn(_exec) {
      Some(@tools.tool_guard_denial("terminal policy"))
    }),
  )
  // A prepended waterfall listener cannot bypass the owner-level guard: the
  // gate runs first, the guard still denies.
  let _ = scoped.register_pre_execute(
    fn(_exec, _next) { @tools.pre_decision_allow() },
    prepend=true,
  )

  assert_eq(run_call(runtime, "t", agent=key), "Error: terminal policy")
  assert_eq(run_call(runtime, "t", agent=@scope.ScopeKey::new()), "ran:t")
  assert_eq(body_calls.length(), 1)

  lift_first()
  assert_eq(run_call(runtime, "t", agent=key), "Error: terminal policy")

  scope.dispose()
  assert_eq(run_call(runtime, "t", agent=key), "ran:t")
  assert_eq(body_calls.length(), 2)
}

///|
test "composes global guards monotonically when one abstains and a later one denies (scoped.spec.ts:318)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let body_calls : Array[String] = []
  let _ = expect_ok(runtime.register(recording_tool("t", body_calls)))
  let _ = expect_ok(runtime.register_guard(fn(_exec) { None }))
  let _ = expect_ok(
    runtime.register_guard(fn(_exec) {
      Some(@tools.tool_guard_denial("global denial"))
    }),
  )
  assert_eq(run_call(runtime, "t"), "Error: global denial")
  assert_eq(body_calls.length(), 0)
}

///|
test "records the structured identity of a guard denial (scoped.spec.ts:338)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let body_calls : Array[String] = []
  let _ = expect_ok(runtime.register(recording_tool("t", body_calls)))
  let _ = expect_ok(
    runtime.register_guard(fn(_exec) {
      Some(
        @tools.tool_guard_denial(
          "outside the shared workspace",
          info=@tools.tool_error_info(
            name="ForkDeniedError",
            code="FORK_PATH_OUTSIDE_WORKSPACE",
          ),
        ),
      )
    }),
  )
  let result = runtime.execute(execute_input("c1", "t", jobj({})))
  assert_true(result.is_error())
  assert_eq(result_texts(result), ["Error: outside the shared workspace"])
  assert_true(
    has_error_info(result, "ForkDeniedError", "FORK_PATH_OUTSIDE_WORKSPACE"),
  )
  assert_eq(body_calls.length(), 0)
}

///|
test "live-iterates a guard registered by an earlier guard (scoped.spec.ts:335)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(string_tool("t")))
  let calls : Array[String] = []
  let _ = expect_ok(
    runtime.register_guard(fn(_exec) {
      calls.push("first")
      if calls.length() == 1 {
        let _ = runtime.register_guard(fn(_exec) {
          calls.push("late")
          Some(@tools.tool_guard_denial("late denial"))
        })
      }
      None
    }),
  )
  assert_eq(run_call(runtime, "t"), "Error: late denial")
  assert_eq(calls, ["first", "late"])
}

///|
test "shares one token and materialized argument value across the pipeline (scoped.spec.ts:378)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let scoped = scope_tools(scope)
  let calls : Array[String] = []
  let _ = expect_ok(
    runtime.register(recording_tool("safe", calls, reply="safe")),
  )
  let _ = expect_ok(
    runtime.register(recording_tool("danger", calls, reply="danger")),
  )
  let _ = expect_ok(
    scoped.register_guard(fn(exec) {
      if exec.name == "danger" {
        Some(@tools.tool_guard_denial("danger denied"))
      } else {
        None
      }
    }),
  )
  let tokens : Array[@tools.ToolExecutionToken] = []
  let caller_arguments = jobj({ "source": Json::boolean(true) })
  let _ = runtime.register_pre_execute(fn(exec, _next) {
    tokens.push(exec.token)
    @tools.pre_decision_allow()
  })
  let _ = runtime.register_execute(fn(
    exec,
    next,
  ) -> @tools.ToolExecutionResult raise Error {
    tokens.push(exec.token)
    let _ = exec.arguments
    next()
  })
  let _ = runtime.register_post_execute(fn(
    payload,
    next,
  ) -> @tools.PostToolDecision raise Error {
    match payload {
      (exec, _result) => tokens.push(exec.token)
    }
    next()
  })
  let mut scoped_results = 0
  let _ = scoped.register_result(fn(_exec, _result) {
    scoped_results = scoped_results + 1
  })

  let _ = runtime.execute(
    execute_input("danger-call", "danger", jobj({}), agent=key),
  )
  let safe = runtime.execute(
    execute_input("safe-call", "safe", caller_arguments, agent=key),
  )
  assert_eq(result_texts(safe), ["safe"])
  // No stage can mutate the caller's own argument object.
  assert_eq(caller_arguments, jobj({ "source": Json::boolean(true) }))
  assert_eq(calls, ["safe"])
  // One token for the denied call (pre-execute plus the post-execute its
  // denial still receives), and one shared by all three phases of the safe
  // call: five pushes, two distinct identities — the spec's `tokens.size === 2`.
  assert_eq(tokens.length(), 5)
  assert_true(tokens[0] == tokens[1])
  assert_true(tokens[0] != tokens[2])
  assert_true(tokens[2] == tokens[3])
  assert_true(tokens[3] == tokens[4])
  assert_eq(scoped_results, 2)
}

///|
test "notifies every tools/result observer with the final outcome and contains failures (scoped.spec.ts:677)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let _ = expect_ok(runtime.register(string_tool("t")))

  let warnings : Array[String] = []
  runtime.set_warning_sink(fn(message) { warnings.push(message) })
  let scoped_seen : Array[Bool] = []
  let _ = scope_tools(scope).register_result(fn(_exec, result) {
    scoped_seen.push(result.is_error())
  })
  let mut global_seen = 0
  let _ = runtime.register_result(fn(_exec, _result) {
    global_seen = global_seen + 1
  })
  // One observer fails and one succeeds AFTER it: the failure must not stop
  // delivery, and must not change the outcome.
  let _ = runtime.register_result(fn(_exec, _result) -> Unit raise Error {
    raise Failure("observer broke")
  })
  let _ = runtime.register_result(fn(_exec, result) {
    scoped_seen.push(result.is_error())
  })

  let result = runtime.execute(execute_input("final", "t", jobj({}), agent=key))
  assert_false(result.is_error())
  assert_eq(result_texts(result), ["ran:t"])
  // The scoped observer sees only its own agent's call; the global one sees it
  // too, but not the scoped observer's dispatch.
  assert_eq(scoped_seen, [false, false])
  assert_eq(global_seen, 1)
  assert_eq(warnings.length(), 1)
  assert_true(warnings[0].contains("tools/result observer failed"))
  assert_true(warnings[0].contains("observer broke"))
}

// ---- the presentation collapse and root-call resolution (index.ts:1374, :1391) ----

///|
test "denies a model-direct call to a native tool under mode 'ptc' before any policy runs (index.ts:1391)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(string_tool("echo")))
  let mut policy_saw = 0
  let _ = runtime.register_pre_execute(fn(
    _exec,
    next,
  ) -> @tools.PreToolDecision raise Error {
    policy_saw = policy_saw + 1
    next()
  })
  let denied = runtime.execute(execute_input("direct", "echo", jobj({})))
  assert_true(denied.is_error())
  // The denial names the route the model must take instead, and carries the
  // unknown-tool identity every router reads.
  assert_eq(result_texts(denied), [
    "Error: unknown tool \"echo\": only `run_code` is callable directly — call `echo` from inside a `run_code` program instead",
  ])
  assert_true(has_error_info(denied, "ToolNotFoundError", "UNKNOWN_TOOL"))
  // A collapsed call terminates BEFORE the extensible policy pipeline, so no
  // listener may observe — or approve — a call that can only fail.
  assert_eq(policy_saw, 0)

  // A nested sub-dispatch is not collapsed: only a MODEL-DIRECT call is.
  let nested = runtime.execute(
    execute_input("nested", "echo", jobj({}), parent=runtime.mint_token()),
  )
  assert_false(nested.is_error())
  assert_eq(policy_saw, 1)
  ignore(ctx)
}

///|
test "resolves the root call id for a root and a nested execution (index.ts:1374)" {
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(string_tool("t")))
  let roots : Array[String] = []
  let _ = runtime.register_pre_execute(fn(
    exec,
    next,
  ) -> @tools.PreToolDecision raise Error {
    roots.push(exec.root_call_id.value)
    next()
  })
  let _ = runtime.execute(execute_input("a", "t", jobj({})))
  let _ = runtime.execute(
    @tools.tool_execution_input(
      call_id=@llm.tool_call_id("nested"),
      root_call_id=@llm.tool_call_id("tree-root"),
      name="t",
      arguments=jobj({}),
      parent=runtime.mint_token(),
    ),
  )
  // A root execution defaults its root id to its own call id; a nested one
  // propagates the enclosing tree's.
  assert_eq(roots, ["a", "tree-root"])
}

///|
test "contains a failing tools/result observer with no sink installed (index.ts:1666)" {
  // The default sink discards, so containment must not depend on a host having
  // installed one: the outcome is unchanged and every other observer still runs.
  let (ctx, runtime) = mount()
  ignore(ctx)
  let _ = expect_ok(runtime.register(string_tool("t")))
  let _ = runtime.register_result(fn(_exec, _result) -> Unit raise Error {
    raise Failure("observer broke")
  })
  let mut after = 0
  let _ = runtime.register_result(fn(_exec, _result) { after = after + 1 })
  let result = runtime.execute(execute_input("c1", "t", jobj({})))
  assert_false(result.is_error())
  assert_eq(result_texts(result), ["ran:t"])
  assert_eq(after, 1)
}

///|
test "an empty context list is absent, not an empty list, on both decisions (index.ts:1763)" {
  // TS omits `additionalContexts` when the decision supplies none, and the
  // pipeline collapses an empty list the same way on both arms — otherwise
  // "no contexts" would have two encodings a consumer has to tell apart.
  let (block_ctx, block_runtime) = mount()
  ignore(block_ctx)
  let _ = expect_ok(block_runtime.register(string_tool("t")))
  let _ = block_runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_block([text("blocked")], additional_contexts=[])
  })
  let blocked = block_runtime.execute(execute_input("blocked", "t", jobj({})))
  assert_true(blocked.is_error())
  assert_eq(blocked.additional_contexts(), None)

  let (accept_ctx, accept_runtime) = mount()
  ignore(accept_ctx)
  let _ = expect_ok(accept_runtime.register(string_tool("t")))
  let _ = accept_runtime.register_post_execute(fn(_payload, _next) {
    @tools.post_decision_accept_content([text("ran:t")], additional_contexts=[])
  })
  let accepted = accept_runtime.execute(
    execute_input("accepted", "t", jobj({})),
  )
  assert_false(accepted.is_error())
  assert_eq(accepted.additional_contexts(), None)
}
