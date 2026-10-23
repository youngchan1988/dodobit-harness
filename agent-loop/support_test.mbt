// Shared fixtures for the `agent-loop` suites.
//
// The stage's spec files build their harness out of a handful of helpers the
// port cannot reuse verbatim: `createUserMessage` minted a uuid in TS
// (`packages/llm/llm/src/message.ts:193`), `ctx.plugin(...)` composed a live
// Cordis graph, and the mock adapter delivered scripted chunks. The port's
// equivalents are below.

///|
/// A deterministic id source, so a message built twice in one test is
/// distinguishable but reproducible across runs.
let support_ids : @agent_loop.MessageIdSource = @agent_loop.message_id_source(
  prefix="support",
)

///|
/// The spec's `createUserMessage({ content: [{type:'text',text}], source: {kind:'user'} })`.
/// Source: `inbox.spec.ts:90-93`.
fn user_message(text : String) -> @llm.Message {
  @llm.create_user_message(
    id=support_ids(),
    content=[@llm.Text({ text, })],
    source=@llm.User,
  )
}

///|
/// A user message with a caller-chosen identity, for identity-sensitive cases.
fn user_message_with_id(id : String, text : String) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id(id),
    content=[@llm.Text({ text, })],
    source=@llm.User,
  )
}

///|
/// A plugin-owned user message, the shape both projections and the tool
/// pipeline's additional contexts publish.
fn plugin_message(plugin : String, text : String) -> @llm.Message {
  @llm.create_user_message(
    id=support_ids(),
    content=[@llm.Text({ text, })],
    source=@llm.Named(plugin, @llm.Undeclared),
  )
}

///|
/// A model-produced assistant message carrying the supplied blocks.
fn assistant_message(
  provider : String,
  model : String,
  content : Array[@llm.ContentBlock],
) -> @llm.Message {
  @llm.create_assistant_message(id=support_ids(), content~, provider~, model~)
}

///|
/// The text of one message's first block, or `None`.
fn first_text(message : @llm.Message) -> String? {
  match message.content {
    [@llm.Text(block), ..] => Some(block.text)
    _ => None
  }
}

///|
/// The roles of a message list, in order — the shape
/// `session.deriveMessages().map(m => m.role)` asserts on.
fn roles(messages : Array[@llm.Message]) -> Array[String] {
  let names : Array[String] = []
  for message in messages {
    names.push(
      match message.role {
        System => "system"
        Developer => "developer"
        User => "user"
        Assistant => "assistant"
        Tool => "tool"
      },
    )
  }
  names
}

///|
/// A collector for the agent-scoped frames one attempt publishes.
struct FrameLog {
  frames : Array[@agent.AssistantStreamFrame]
}

///|
/// An empty frame log.
fn FrameLog::new() -> FrameLog {
  { frames: [], }
}

///|
/// Record one frame.
fn FrameLog::push(self : FrameLog, frame : @agent.AssistantStreamFrame) -> Unit {
  self.frames.push(frame)
}

///|
/// A detached copy of everything recorded so far.
fn FrameLog::frames(self : FrameLog) -> Array[@agent.AssistantStreamFrame] {
  self.frames.copy()
}

///|
/// The revision allocator the specs' attempts use: 1, 2, 3, …
fn counter_source(start : Int) -> () -> Int {
  let counter : Ref[Int] = { val: start, }
  fn() {
    counter.val = counter.val + 1
    counter.val
  }
}
