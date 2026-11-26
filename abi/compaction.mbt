// Context compaction: replace an old span of the derived history with a
// single checkpoint user message carrying an LLM summary.
//
// Ported from the dsh kernel's compaction engine (`dsh-compaction-basic`):
// the same durable event shapes (`compaction/start|summary|end` Extension
// events, a `user/message` checkpoint appended with `surface_op=Replace` and
// `source_event_seqs` covering every shadowed surface node), the same
// threshold/retain spec, and the fail-open posture. Deviations:
// - Token accounting is a chars/4 heuristic over the derived messages (the
//   TS token-meter service is not ported); the context window comes from the
//   session's request context when available, otherwise the configured
//   fallback threshold applies directly.
// - The trigger runs after a turn completes (and via the manual export)
//   instead of on the `agent/pre-step` waterfall; a long multi-step turn can
//   therefore overshoot before compacting.
// - Tool-pairing balance keeps tool-call/result pairs inside one side of the
//   cut; the reference's pruner (`compaction/prune`) is not ported.

///|
/// The model-facing summarization instruction (reference `COMPACTION_INSTRUCTION`,
/// condensed): eight fixed Markdown sections, exact strings preserved.
fn compaction_instruction() -> String {
  "Summarize the conversation above so it can be replaced by a compact checkpoint. Reply with ONLY a Markdown summary in exactly these sections, in order, writing (none) for an empty section:\n## Primary Request and Intent\n## Key Technical Concepts\n## Files and Code\n## Errors and Fixes\n## Pending Jobs\n## Current Work\n## Next Step\n## Critical Context\nPreserve exact file paths, commands, error strings, numbers, and signatures. Faithfully record user corrections and decisions. Do not mention the summarization itself. If the conversation already contains a <compacted-summary> block, treat it as a previous checkpoint and merge it, not copy it."
}

///|
fn compaction_preamble() -> String {
  "This is an automatically generated checkpoint condensing an earlier span of the conversation. The original messages remain in the durable session log; on the model-facing surface they are replaced by the summary below."
}

///|
/// Rough token estimate for one message: JSON length / 4.
fn estimate_message_tokens(message : @llm.Message) -> Int {
  @llm.message_to_json(message).stringify().length() / 4
}

///|
/// One surface node: its seq plus the message it derives to.
priv struct SurfaceNode {
  seq : Int
  message : @llm.Message
  tokens : Int
  calls : Int
  results : Int
}

///|
/// Collect the live surface as nodes, looking events up by seq in the
/// snapshot (the session log itself is private to the session package).
fn surface_nodes(session : @session.Session) -> Array[SurfaceNode] raise {
  let seqs = match session.surface().nodes() {
    Ok(seqs) => seqs
    Err(error) => fail("surface nodes unavailable: \{error.message()}")
  }
  let by_seq : Map[Int, @session.SessionEvent] = Map::new()
  for event in session.snapshot_events() {
    by_seq[event.seq.value] = event
  }
  let nodes : Array[SurfaceNode] = []
  for seq in seqs {
    match by_seq.get(seq.value) {
      Some(event) =>
        match session.derive_event_message(event) {
          Some(message) => {
            let mut calls = 0
            for block in message.content {
              match block {
                @llm.ToolCall(_) => calls = calls + 1
                _ => ()
              }
            }
            let results = if message.role is @llm.Role::Tool { 1 } else { 0 }
            nodes.push({
              seq: seq.value,
              message,
              tokens: estimate_message_tokens(message),
              calls,
              results,
            })
          }
          None => ()
        }
      None => fail("surface seq \{seq.value} missing from the event snapshot")
    }
  }
  nodes
}

///|
/// The compaction spec: trigger threshold and the retained-tail budget.
/// With a configured context window the reference ratios apply (threshold =
/// min(0.8 * window, configured), retain = 0.2 * threshold); without one
/// (mock / unknown adapter) the configured fallback threshold is the spec.
fn compaction_spec(state : HostState, session : @session.Session) -> (Int, Int) {
  let context_window = match session.request_context() {
    Some(context) => context.context_window
    None => None
  }
  match context_window {
    Some(window) => {
      let ratio = window * 8 / 10
      let threshold = if ratio < state.compaction_threshold.val {
        ratio
      } else {
        state.compaction_threshold.val
      }
      (threshold, threshold / 5)
    }
    None => (state.compaction_threshold.val, state.compaction_threshold.val / 5)
  }
}

///|
/// Run one compaction pass on the session. Returns a report JSON when a
/// compaction committed, or None when there was nothing to compact (below
/// threshold, empty range). Raises on hard failures; callers decide the
/// degradation (auto: warn + continue, manual: return the error).
fn compact_session_once(
  state : HostState,
  agent : @agent.Agent[HostService],
) -> Json? raise {
  let session = agent.session()
  let nodes = surface_nodes(session)
  if nodes.length() < 2 {
    return None
  }
  let (threshold, retain) = compaction_spec(state, session)
  let mut total = 0
  for node in nodes {
    total = total + node.tokens
  }
  if total < threshold {
    return None
  }
  // Retained tail: walk from the end until the budget is met. Node 0 (the
  // system prompt) is never compacted, so the tail stops above it.
  let mut tail_start = nodes.length()
  let mut accumulated = 0
  while tail_start > 1 && accumulated < retain {
    accumulated = accumulated + nodes[tail_start - 1].tokens
    tail_start = tail_start - 1
  }
  // Compactable span [1, span_end): pull the cut back to the nearest
  // position where every tool call issued inside the span also has its
  // result inside the span.
  let mut span_end = tail_start
  while span_end > 2 {
    let mut balance = 0
    let mut index = 1
    while index < span_end {
      balance = balance + nodes[index].calls - nodes[index].results
      index = index + 1
    }
    if balance == 0 {
      break
    }
    span_end = span_end - 1
  }
  if span_end <= 2 {
    return None
  }
  let start_seq = nodes[1].seq
  let end_seq = nodes[span_end - 1].seq
  let shadowed : Array[Int] = []
  let mut shadowed_tokens = 0
  let mut index = 1
  while index < span_end {
    shadowed.push(nodes[index].seq)
    shadowed_tokens = shadowed_tokens + nodes[index].tokens
    index = index + 1
  }
  let summary_text = summarize_span(state, nodes[0].message, nodes, span_end)
  let compaction_id = "c\{state.compaction_seq.val}"
  state.compaction_seq.val = state.compaction_seq.val + 1
  // 1. start marker (turn is null: compaction runs outside any open turn).
  let _ = session.append(
    @session.Extension(
      "compaction/start",
      Json::object({
        "compactionId": Json::string(compaction_id),
        "turn": Json::null(),
        "source": Json::string("dodobit-compaction"),
      }),
    ),
  )
  let summary_blocks : Json = Json::array([
    Json::object({
      "type": Json::string("text"),
      "text": Json::string(summary_text),
    }),
  ])
  let shadowed_json : Array[Json] = shadowed.map(fn(seq) {
    Json::number(seq.to_double())
  })
  // 2. summary marker: full payload for the UI and the v4 relationships.
  let summary_event = session.append(
    @session.Extension(
      "compaction/summary",
      Json::object({
        "compactionId": Json::string(compaction_id),
        "summary": summary_blocks,
        "llmStreamCall": Json::boolean(true),
        "rawOutput": summary_blocks,
        "shadowedRange": Json::object({
          "start": Json::number(start_seq.to_double()),
          "end": Json::number(end_seq.to_double()),
        }),
        "shadowedSeqs": Json::array(shadowed_json),
        "shadowedTokenCount": Json::number(shadowed_tokens.to_double()),
        "provider": Json::string(state.provider),
        "model": Json::string(state.model),
      }),
    ),
  )
  // 3. The checkpoint message replaces the span on the model-facing surface;
  //    sourceEventSeqs must cover every shadowed node (surface validator).
  let checkpoint = @llm.create_user_message(
    id=@llm.message_id(host_next_message_id()),
    content=[
      @llm.Text({
        text: "\{compaction_preamble()}\n\n<compacted-summary>\n\{summary_text}\n</compacted-summary>",
      }),
    ],
    source=@llm.Named("compact-checkpoint", @llm.Recall),
  )
  let sources : Array[@session.SessionSeq] = []
  for seq in shadowed {
    match @session.session_seq(seq) {
      Ok(value) => sources.push(value)
      Err(message) => fail("invalid shadowed seq: \{message}")
    }
  }
  sources.push(summary_event.seq)
  let _ = session.append(
    @session.UserMessage(checkpoint),
    surface_op=@session.Replace(seq_of(start_seq), seq_of(end_seq)),
    source_event_seqs=sources,
  )
  // 4. end marker closes the lifecycle.
  let _ = session.append(
    @session.Extension(
      "compaction/end",
      Json::object({
        "compactionId": Json::string(compaction_id),
        "turn": Json::null(),
      }),
    ),
  )
  Some(
    Json::object({
      "compactionId": Json::string(compaction_id),
      "shadowedCount": Json::number(shadowed.length().to_double()),
      "shadowedTokens": Json::number(shadowed_tokens.to_double()),
      "totalTokens": Json::number(total.to_double()),
    }),
  )
}

///|
fn seq_of(value : Int) -> @session.SessionSeq raise {
  match @session.session_seq(value) {
    Ok(seq) => seq
    Err(message) => fail("invalid seq \{value}: \{message}")
  }
}

///|
/// One summarization call over the span: system message + span messages +
/// the instruction as the final user message (reference shape, reusing the
/// provider prefix for cache). Returns the joined summary text.
fn summarize_span(
  state : HostState,
  system_message : @llm.Message,
  nodes : Array[SurfaceNode],
  span_end : Int,
) -> String raise {
  let messages : Array[Json] = [@llm.message_to_json(system_message)]
  let mut index = 1
  while index < span_end {
    messages.push(@llm.message_to_json(nodes[index].message))
    index = index + 1
  }
  messages.push(
    @llm.message_to_json(
      @llm.create_user_message(
        id=@llm.message_id(host_next_message_id()),
        content=[@llm.Text({ text: compaction_instruction(), })],
        source=@llm.Named("compaction-instruction", @llm.Undeclared),
      ),
    ),
  )
  let request = Json::object({
    "provider": Json::string(state.provider),
    "model": Json::string(state.model),
    "purpose": Json::string("compaction"),
    "messages": Json::array(messages),
    "tools": Json::null(),
  })
  let response = (state.io.llm_request)(request.stringify())
  let parsed = @json.parse(response)
  let text : Array[String] = []
  match parsed {
    Array(records) =>
      for record in records {
        match decode_chunk(record) {
          Some(@llm.BlockEnd(_, block)) =>
            match block {
              @llm.Text(payload) => text.push(payload.text)
              _ => ()
            }
          _ => ()
        }
      }
    Object(_) =>
      match field(parsed, "error") {
        Some(String(message)) => fail("summarization failed: \{message}")
        _ => fail("summarization response has neither chunks nor an error")
      }
    _ => fail("summarization response must be a JSON array")
  }
  let summary = text.join("")
  if summary == "" {
    fail("summarization produced no text summary content")
  }
  summary
}

///|
/// The post-turn auto trigger: fail-open, warn-only (reference posture).
fn maybe_auto_compact(
  state : HostState,
  agent : @agent.Agent[HostService],
) -> Unit {
  try {
    let _ = compact_session_once(state, agent)
  } catch {
    error =>
      emit_warning(
        state.io,
        "auto compaction failed: \{@llm.error_chain(error)}; continuing",
      )
  }
}

///|
/// Manual compaction for one session (the /compact entry).
pub fn abi_compact_session(session_id : String) -> String {
  try {
    let state = require_state()
    let agent = require_agent(state, session_id)
    match compact_session_once(state, agent) {
      Some(report) => ok_json(report)
      None => ok_json(Json::object({ "compacted": Json::boolean(false) }))
    }
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}
