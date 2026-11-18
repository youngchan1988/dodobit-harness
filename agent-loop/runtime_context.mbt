// Durable projection state for the two loop-owned surface messages the system
// prompt plugin forms: the system prompt (surface node 0 and any in-history
// replacement) and the dynamic runtime-context snapshot.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/src/runtime-context.ts` (159 lines).
//
// # Deviations from the TS source, all deliberate
//
// **`createSystemMessage` / `createUserMessage` minted a UUID; the port takes
// an id source.** `message.ts:193` stamps every created message with
// `brandString<MessageId>(randomUUID())`, so the TS projections are pure
// functions of their arguments. The port's `@llm.create_system_message` /
// `create_user_message` require the caller to supply the identity
// (`llm/message.mbt`), because the port has no UUID source and the chain's
// test convention is determinism. Both projections therefore take a
// `MessageIdSource`, defaulting to a per-instance counter. The identity is
// invisible to every assertion the specs make — they compare roles, content,
// and surface positions — so the default is not a semantic change: the TS
// uuid is equally opaque.
//
// **`ctx.on('session/event')` is the store's own event feed.** `:129`
// subscribes through Cordis. The port's session package owns its event feed
// rather than a context bus (`session/session.mbt` file header), so the
// projection takes the `SessionStore` it follows and subscribes through
// `on_event`, exactly as `SessionProjectionRegistry` does. The listener
// filters on the session it was built for, which is what `:130`'s
// `subject !== session` guard does. The TS disposer the subscription returns
// has no port; the subscription lasts as long as the store, which is the
// lifetime TS gave it (the projection's `ctx` outlives every projection
// instance).
//
// **`intent` is a struct, not an object literal.** `:31` types the field as
// `SurfaceIntent<'system/message'>` = `{ surfaceOp, sourceEventSeqs? }`. The
// port's `Session::append` takes those two as separate arguments
// (`session/session.mbt`), so `SystemPromptIntent` carries the pair.
//
// **`isOwned` pattern-matches the source.** `:17-19` tests
// `message.source.kind === SOURCE`. The
// port's `MessageSource::Named(String, ContextForm)` is matched directly,
// which is the same test with the `kind` tag carried by the variant.
//
// **`textOf` is `text_of` and reads the single block.** `:21-24` returns the
// text only when the message holds exactly one `text` block. The port matches
// `content` for exactly `[Text(..)]`, which is the same predicate.

///|
/// The producer kind the runtime-context snapshot is attributed to.
/// Source: `:14` `SOURCE = 'runtime-context'`.
///
/// An earlier revision spelled this with the system-prompt plugin's module
/// name, which made every durable snapshot claim a `kind` upstream never
/// produces. The value is the source `kind` itself: `MessageSource::Named`
/// encodes it as the message's producer tag (`agent-loop/message_json.mbt`), and
/// the loop's admission pass matches on it to recognise a snapshot the
/// projection already owns.
pub let system_prompt_source : String = "runtime-context"

///|
/// The snapshot a cleared runtime context is recorded as.
/// Source: `:15` `CLEARED`.
pub let cleared_runtime_context : String = "Current runtime context: none. Earlier runtime-context snapshots no longer apply."

///|
/// A source of fresh message identities. See the file header for why the port
/// takes one where TS minted a uuid.
pub type MessageIdSource = () -> @llm.MessageId

///|
/// A deterministic id source: `<prefix>-<n>` from one per-source counter.
pub fn message_id_source(prefix? : String = "message") -> MessageIdSource {
  let counter : Ref[Int] = { val: 0, }
  fn() {
    counter.val = counter.val + 1
    @llm.message_id("\{prefix}-\{counter.val}")
  }
}

///|
/// Decode one message's single text block, or `None` when it holds anything
/// else. Source: `:21-24` `textOf`.
fn text_of(message : @llm.Message) -> String? {
  match message.content {
    [@llm.Text(block)] => Some(block.text)
    _ => None
  }
}

///|
/// Whether a message is this plugin's own context. Source: `:17-19` `isOwned`.
fn is_owned(message : @llm.Message) -> Bool {
  match message.source {
    Named(name, _) => name == system_prompt_source
    _ => false
  }
}

///|
/// Whether a message is one of this plugin's runtime-context snapshots.
///
/// The loop's admission pass needs the same test the projection uses to
/// recognise its own retained snapshots: `agent.ts:413` compares
/// `message.source.kind === 'runtime-context'`, and the pre-step decision may
/// hand back an older snapshot that the freshly projected one has to replace
/// at its accepted position.
pub fn is_runtime_context_message(message : @llm.Message) -> Bool {
  is_owned(message)
}

///|
/// One uncommitted system-prompt surface operation for request admission or
/// reconciliation. Source: `:27-32` `SystemPromptCommit`.
pub(all) struct SystemPromptCommit {
  /// Rendered prompt or empty content: an empty head records no prompt; empty
  /// tails are dormant.
  message : @llm.Message
  /// `Append` for a new system node, otherwise a replacement of one surviving
  /// system node.
  intent : SystemPromptIntent
}

///|
/// The surface operation and its cited source events. Source: the
/// `SurfaceIntent<'system/message'>` payload at `:31`, split into the two
/// arguments `Session::append` takes.
pub(all) struct SystemPromptIntent {
  /// Where the new node lands.
  op : @session.SurfaceOp
  /// Surviving nodes this commit cites, when it replaces rather than appends.
  source_event_seqs : Array[@session.SessionSeq]?
}

///|
/// The request-series facts one prompt decision is made under.
/// Source: `:35-44` `SystemPromptDecisionInput`.
pub(all) struct SystemPromptDecisionInput {
  /// Whether the prepared route for this attempt reads a later `system`
  /// message as the effective prompt.
  in_history : Bool
  /// Whether this step's request starts a new model-message series: a
  /// pre-step listener declared one, the surface was replaced since the last
  /// request, or the assembled tool schemas differ from the logged header.
  starts_series : Bool
}

///|
/// One surviving `system/message` node: its seq and the effective text it
/// carries (`None` when the node holds something other than one text block).
priv struct SystemNode {
  seq : @session.SessionSeq
  text : String?
}

///|
/// Decides how a rendered system prompt reaches the surface without owning the
/// commit. The first prompt, even empty, reserves surface node 0.
/// A capable continuing series appends changed nonempty text after the
/// cached history. An incapable route, broken series, or cleared prompt instead
/// normalizes the first system node and empties later active nodes. A series
/// start whose latest surviving node already holds the rendering emits nothing:
/// moving the same text to node 0 would change the request prefix without
/// changing the prompt, so the provider prefix cache would be lost for nothing.
/// Dormant empty tails do not supply effective text or require repeated
/// replacements.
/// Source: `:60-106` `SystemPromptProjection` (`2676c67f32`).
pub struct SystemPromptProjection {
  priv session : @session.Session
  priv ids : MessageIdSource
}

///|
/// Bind one projection to the session whose surface it reconciles.
pub fn SystemPromptProjection::new(
  session : @session.Session,
  ids? : MessageIdSource,
) -> SystemPromptProjection {
  { session, ids: ids.unwrap_or(message_id_source(prefix="system-prompt")), }
}

///|
/// The surviving surface nodes, with a fold failure raised rather than
/// collapsed: `SurfaceManager::nodes` returns the failure as a `Result`
/// (`session/surface.mbt:960`), and every caller in this module treats it as
/// the throw `session.surface.nodes` performs in TS.
fn surface_nodes(
  session : @session.Session,
) -> Array[@session.SessionSeq] raise {
  match session.surface().nodes() {
    Ok(nodes) => nodes
    Err(error) => raise error
  }
}

///|
/// The surviving `system/message` nodes in surface order.
/// Source: `:64-75` `systemNodes`.
fn SystemPromptProjection::system_nodes(
  self : SystemPromptProjection,
) -> Array[SystemNode] raise {
  let nodes : Array[SystemNode] = []
  for seq in surface_nodes(self.session) {
    match self.session.event_at(seq) {
      None => ()
      Some(event) =>
        match event.data {
          SystemMessage(data) => {
            let text = if data.message.content.length() == 0 {
              Some("")
            } else {
              text_of(data.message)
            }
            nodes.push({ seq, text, })
          }
          _ => ()
        }
    }
  }
  nodes
}

///|
/// Whether a node still carries effective text. `:89` / `:91` test
/// `node.text !== ''`, which `undefined` satisfies — a node holding a
/// reasoning block or several text blocks is NOT dormant.
fn has_effective_text(node : SystemNode) -> Bool {
  match node.text {
    Some(text) => text != ""
    None => true
  }
}

///|
/// Build the replacement commit that normalizes one surviving node.
/// Source: `:100-105` `replace`.
fn SystemPromptProjection::replace(
  self : SystemPromptProjection,
  seq : @session.SessionSeq,
  text : String,
) -> SystemPromptCommit {
  {
    message: @llm.create_system_message(id=(self.ids)(), text~),
    intent: { op: @session.Replace(seq, seq), source_event_seqs: Some([seq]), },
  }
}

///|
/// Build the append commit that opens a new system node.
/// Source: `:87` and `:97` — `{ message: createSystemMessage(...), intent: { surfaceOp: 'append' } }`.
fn SystemPromptProjection::append(
  self : SystemPromptProjection,
  rendered : String,
) -> SystemPromptCommit {
  {
    message: @llm.create_system_message(id=(self.ids)(), text=rendered),
    intent: { op: @session.Append, source_event_seqs: None, },
  }
}

///|
/// Reconcile effective text and retained nodes with the prepared route and
/// series.
///
/// - `rendered` — the fully rendered system prompt; `''` when none is active.
/// - `input` — the route capability and series facts for this step.
///
/// Returns ordered per-node updates; an empty list means no update is needed.
/// Source: `:83-98` `project`.
pub fn SystemPromptProjection::project(
  self : SystemPromptProjection,
  rendered : String,
  input : SystemPromptDecisionInput,
) -> Array[SystemPromptCommit] raise {
  let nodes = self.system_nodes()
  let head = match nodes {
    [] => return [self.append(rendered)]
    [first, ..] => first
  }
  let mut latest : SystemNode = head
  for node in nodes {
    if has_effective_text(node) {
      latest = node
    }
  }
  if !input.in_history ||
    rendered.length() == 0 ||
    (input.starts_series && latest.text != Some(rendered)) {
    let updates : Array[SystemPromptCommit] = []
    for index = 1; index < nodes.length(); index = index + 1 {
      let node = nodes[index]
      if has_effective_text(node) {
        updates.push(self.replace(node.seq, ""))
      }
    }
    if head.text != Some(rendered) {
      updates.push(self.replace(head.seq, rendered))
    }
    return updates
  }
  if latest.text == Some(rendered) {
    return []
  }
  [self.append(rendered)]
}

///|
/// One retained runtime-context snapshot: its seq and the text it carried.
priv struct RetainedSnapshot {
  seq : @session.SessionSeq
  text : String?
}

///|
/// Tracks the last retained runtime-context snapshot without owning its
/// commit. `None` means no snapshot ever existed; `Some(None)` means none is
/// retained. Source: `:108-158` `RuntimeContextProjection`.
pub struct RuntimeContextProjection {
  /// The newest snapshot still present on the surface, if any.
  ///
  /// Boxed in a `Ref` because the live listener below outlives the
  /// constructor call and must observe the same cell — TS's `this.retained`
  /// is reached through the instance, and a MoonBit closure over a struct
  /// field would otherwise capture the field, not its home.
  priv retained : Ref[RetainedSnapshot?]
  /// Whether the restore scan ever saw an owned snapshot; TS distinguishes
  /// `undefined` ("no snapshot ever existed") from `null` ("none retained").
  priv restored : Ref[Bool]
  priv ids : MessageIdSource
}

///|
/// Whether a set of cited source events names one seq.
fn cites(seqs : Array[@session.SessionSeq]?, seq : @session.SessionSeq) -> Bool {
  match seqs {
    Some(list) => list.contains(seq)
    None => false
  }
}

///|
/// Restore projection state once, then follow authoritative session events.
///
/// - `store` — the session store whose event feed is followed.
/// - `session` — session receiving projected messages.
///
/// Source: `:118-139` `constructor`.
pub fn RuntimeContextProjection::new(
  store : @session.SessionStore,
  session : @session.Session,
  ids? : MessageIdSource,
) -> RuntimeContextProjection raise {
  let retained : Ref[RetainedSnapshot?] = { val: None, }
  let restored : Ref[Bool] = { val: false, }
  // `:119-127` — the surface set is read once, then the log is scanned newest
  // first and the first VISIBLE owned snapshot wins. An owned snapshot that a
  // later replacement shadowed marks the projection as "nothing retained" and
  // the scan continues past it.
  let surface = surface_nodes(session)
  let events = session.snapshot_events()
  for index = events.length() - 1; index >= 0; index = index - 1 {
    let event = events[index]
    match event.data {
      UserMessage(message) =>
        if is_owned(message) {
          restored.val = true
          if surface.contains(event.seq) {
            retained.val = Some({ seq: event.seq, text: text_of(message), })
            break
          }
        }
      _ => ()
    }
  }
  // `:129-138` — the live feed. Insertion replaces the retained snapshot;
  // otherwise a replacement surface event citing it retires it.
  store.on_event((subject, event) => {
    if subject.id() != session.id() {
      return
    }
    // `:131-136` is an `if`/`else if`: the retirement arm runs for every
    // event the insertion arm did not take, including a user message whose
    // producer is not this plugin.
    let inserted = match event.data {
      UserMessage(message) =>
        if is_owned(message) {
          retained.val = Some({ seq: event.seq, text: text_of(message), })
          true
        } else {
          false
        }
      _ => false
    }
    if !inserted {
      match retained.val {
        Some(snapshot) => {
          let replacement = @session.is_replacement_surface_event(event)
          let cites_snapshot = cites(event.source_event_seqs, snapshot.seq)
          if replacement && cites_snapshot {
            retained.val = None
          }
        }
        None => ()
      }
    }
  })
  {
    retained,
    restored,
    ids: ids.unwrap_or(message_id_source(prefix="runtime-context")),
  }
}

///|
/// Create an uncommitted snapshot only when the retained value differs.
///
/// - `current` — fully rendered dynamic context.
/// - `sections` — named contributions that formed the current snapshot.
///
/// Returns a candidate user message, or `None` when no update is needed.
/// Source: `:147-157` `project`.
pub fn RuntimeContextProjection::project(
  self : RuntimeContextProjection,
  current : String,
  sections : Array[@llm.ContextSnapshotSection],
) -> @llm.Message? {
  if !self.restored.val && current.length() == 0 {
    return None
  }
  let snapshot = if current.length() == 0 {
    cleared_runtime_context
  } else {
    current
  }
  match self.retained.val {
    Some(retained) => if retained.text == Some(snapshot) { return None }
    None => ()
  }
  Some(
    @llm.create_user_message(
      id=(self.ids)(),
      content=[@llm.Text({ text: snapshot, })],
      source=if sections.length() == 0 {
        // The cleared marker has no contributions left to attribute.
        @llm.Named(system_prompt_source, @llm.Undeclared)
      } else {
        @llm.Named(system_prompt_source, @llm.Snapshot(sections))
      },
    ),
  )
}
