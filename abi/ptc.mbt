// PTC run_code: the dispatch bridge that turns the schema half (already
// ported in tools/ptc_schema.mbt) into a working program transport.
//
// Architecture (reference: tool-executor-ptc + ptc-runtime-node): the run_code
// tool executes the program in a host-side sandbox runtime (a Node sub-worker,
// mirrored on the reference's managed subprocess). Inside the program,
// `tools.<name>(args)` performs a nested dispatch: the runtime hands the call
// back to this wasm module through the re-entrant `abi_ptc_dispatch` export,
// which runs the FULL native pipeline (pre-execute/approval included) under a
// child execution token, appends the `tool/ptc-dispatch-start|dispatch` audit
// events, and returns the value to the program. Sub-call details live only in
// the audit events — the model sees the curated `{logs, result}` envelope.
//
// Deviations from the reference, all deliberate:
// - Per-call execution only (no persistent-in-memory REPL state).
// - The dispatch pump serializes nested calls (single lane); the reference
//   overlaps parallel-safe calls up to a configured cap.
// - Dispatch payloads are capped at 256 KiB per message (the reference's
//   control channel allows 128 MiB).
// - The SDK renderer emits minimal TS declarations; the reference renders
//   richer signatures.

///|
/// One in-flight run_code program: nested dispatches resolve against it.
priv struct PtcContext {
  runtime : @tools.ToolRuntime[HostService]
  session : @session.Session
  scope : @scope.ScopeKey?
  parent_call_id : @llm.ToolCallId
  parent_token : @tools.ToolExecutionToken
  mut sub_calls : Int
}

///|
let ptc_context : Ref[PtcContext?] = Ref(None)

///|
fn render_sdk_ts(
  schemas : Array[@tools.ToolSdkSchema],
  _format : @tools.PtcProgramFormat,
) -> String {
  let lines : Array[String] = []
  lines.push(
    "// Available tool bindings — call with `await tools.<name>({...})`.",
  )
  for schema in schemas {
    lines.push("// \{schema.description}")
    lines.push(
      "declare function \{schema.name}(args: object): Promise<\{schema.output.stringify()}>",
    )
  }
  if schemas.length() == 0 {
    lines.push("// No other tools are available in this deployment.")
  }
  lines.join("\n")
}

///|
fn ptc_timeout_default_ms() -> Int {
  120_000
}

///|
fn ptc_timeout_max_ms() -> Int {
  600_000
}

///|
/// Mount the PTC runtime seam and the dispatch bridge on the shared runtime.
/// run_code only becomes visible to scopes presented as Ptc (`present_as`);
/// native scopes keep the ordinary tool surface.
fn mount_ptc(state : HostState) -> Unit raise {
  @tools.register_sdk_renderer("typescript", render_sdk_ts)
  state.tools.mount_ptc_runtime(
    Some(
      @tools.ptc_runtime_seam(
        language="typescript",
        program_format=@tools.PtcProgramFormat::FunctionBody,
        execution_instructions="Each tool binding resolves through the full native pipeline; a denied approval raises ToolCallError with the tool name.",
        timeout=@tools.PtcTimeoutBudget::{
          default_ms: ptc_timeout_default_ms(),
          max_ms: ptc_timeout_max_ms(),
        },
      ),
    ),
  )
  state.tools.install_ptc_dispatch(
    @tools.ptc_dispatch_seam(fn(args, exec) { ptc_execute(state, args, exec) }),
  )
}

///|
/// The dispatch bridge body: validate controls, hand the program to the host
/// runtime, and surface the curated `{logs, result}` envelope.
fn ptc_execute(
  state : HostState,
  args : Json,
  exec : @tools.ToolRunContext,
) -> Json raise {
  let code = field_string(args, "code").unwrap_or("")
  if code == "" {
    raise Failure("invalid code: expected a non-empty string")
  }
  let timeout = match field_int(args, "timeoutMs") {
    Some(requested) =>
      if requested <= 0 {
        raise Failure(
          "invalid timeoutMs: expected a positive number, got \{requested}",
        )
      } else if requested > ptc_timeout_max_ms() {
        ptc_timeout_max_ms()
      } else {
        requested
      }
    None => ptc_timeout_default_ms()
  }
  let schemas = match exec.agent {
    Some(scope) => state.tools.sdk_schemas(scope~)
    None => state.tools.sdk_schemas()
  }
  let tools_json : Array[Json] = schemas.map(fn(schema) {
    Json::object({
      "name": Json::string(schema.name),
      "description": Json::string(schema.description),
    })
  })
  let fields : Map[String, Json] = Map::new()
  fields["op"] = Json::string("ptc_run")
  fields["code"] = Json::string(code)
  fields["timeoutMs"] = Json::number(timeout.to_double())
  fields["cwd"] = Json::string(local_session_cwd(state.agents, exec.agent))
  fields["tools"] = Json::array(tools_json)
  let agent = match exec.agent {
    Some(_) => local_agent_of_scope(state.agents, exec.agent.unwrap())
    None => None
  }
  let session = match agent {
    Some(agent) => agent.session()
    None => fail("run_code requires the live calling agent")
  }
  ptc_context.val = Some({
    runtime: state.tools,
    session,
    scope: exec.agent,
    parent_call_id: exec.call_id,
    parent_token: exec.token,
    sub_calls: 0,
  })
  let raw = (state.io.exec)(Json::object(fields).stringify())
  ptc_context.val = None
  match @json.parse(raw) {
    Object(entries) =>
      match entries.get("ok") {
        Some(True) =>
          match entries.get("data") {
            Some(data) => data
            _ => fail("ptc_run response missing data")
          }
        _ =>
          match entries.get("error") {
            // Failure renders the message through the error chain; the
            // structured CODE_RUN_FAILED suberror loses its payload there.
            Some(String(message)) =>
              fail("run_code failed (CODE_RUN_FAILED): \{message}")
            _ => fail("ptc_run response failed")
          }
      }
    _ => fail("ptc_run response is not an object")
  }
}

///|
/// The re-entrant nested dispatch entry. The host runtime calls this while
/// the run_code program is parked inside `host_exec`; the wasm ABI permits an
/// export call nested inside an import call on the same thread.
pub fn abi_ptc_dispatch(call : String) -> String {
  try {
    let state = require_state()
    let context = match ptc_context.val {
      Some(context) => context
      None => fail("no run_code execution is in progress")
    }
    let parsed = @json.parse(call)
    let name = field_string(parsed, "name").unwrap_or("")
    if name == "" {
      fail("dispatch requires a tool name")
    }
    let arguments = match field_string(parsed, "arguments") {
      Some(raw) => @json.parse(raw)
      None => Json::object({})
    }
    context.sub_calls = context.sub_calls + 1
    let sub_call_id = "\{context.parent_call_id.value}:ptc:\{context.sub_calls}"
    let call_id = @llm.tool_call_id(sub_call_id)
    let arguments_json = arguments.stringify()
    let _ = context.session.append(
      @session.Extension(
        "tool/ptc-dispatch-start",
        Json::object({
          "rootCallId": Json::string(context.parent_call_id.value),
          "parentCallId": Json::string(context.parent_call_id.value),
          "subCallId": Json::string(sub_call_id),
          "name": Json::string(name),
          "arguments": Json::string(arguments_json),
        }),
      ),
    )
    let input : @tools.ToolExecutionInput = match context.scope {
      Some(scope) =>
        @tools.tool_execution_input(
          call_id~,
          name~,
          arguments~,
          root_call_id=context.parent_call_id,
          agent=scope,
          parent=context.parent_token,
        )
      None =>
        @tools.tool_execution_input(
          call_id~,
          name~,
          arguments~,
          root_call_id=context.parent_call_id,
          parent=context.parent_token,
        )
    }
    let result = context.runtime.execute(input)
    let outcome : Map[String, Json] = Map::new()
    outcome["subCallId"] = Json::string(sub_call_id)
    match result {
      @tools.Success(success) => {
        outcome["isError"] = Json::boolean(false)
        outcome["value"] = success.value
        let _ = context.session.append(
          @session.Extension(
            "tool/ptc-dispatch",
            Json::object({
              "rootCallId": Json::string(context.parent_call_id.value),
              "parentCallId": Json::string(context.parent_call_id.value),
              "subCallId": Json::string(sub_call_id),
              "name": Json::string(name),
              "arguments": Json::string(arguments_json),
              "isError": Json::boolean(false),
              "content": Json::array(
                success.content.map(fn(block) {
                  @llm.content_block_to_json(block)
                }),
              ),
            }),
          ),
        )
      }
      @tools.Failed(failure) => {
        outcome["isError"] = Json::boolean(true)
        outcome["message"] = Json::string(failure.error.message)
        let _ = context.session.append(
          @session.Extension(
            "tool/ptc-dispatch",
            Json::object({
              "rootCallId": Json::string(context.parent_call_id.value),
              "parentCallId": Json::string(context.parent_call_id.value),
              "subCallId": Json::string(sub_call_id),
              "name": Json::string(name),
              "arguments": Json::string(arguments_json),
              "isError": Json::boolean(true),
              "content": Json::array(
                failure.content.map(fn(block) {
                  @llm.content_block_to_json(block)
                }),
              ),
              "error": Json::object({
                "name": Json::string(name),
                "message": Json::string(failure.error.message),
              }),
            }),
          ),
        )
      }
    }
    ok_json(Json::object(outcome))
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Present one session's tools in `ptc` mode (only run_code + the SDK prompt)
/// or back to `native`. A scope accepts one mode declaration per lifetime, so
/// switching back after switching to ptc is refused.
pub fn abi_set_tool_mode(session_id : String, mode : String) -> String {
  try {
    let state = require_state()
    let agent = require_agent(state, session_id)
    let runtime = state.tools.at(agent.ctx())
    match mode {
      "ptc" =>
        match runtime.present_as(@tools.Ptc) {
          Ok(_) => ok_json(Json::object({ "mode": Json::string("ptc") }))
          Err(message) => error_json(message)
        }
      "native" =>
        match runtime.present_as(@tools.Native) {
          Ok(_) => ok_json(Json::object({ "mode": Json::string("native") }))
          Err(message) => error_json(message)
        }
      _ => error_json("unknown mode: \{mode}")
    }
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}
