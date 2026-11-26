// Durable admission state for the dynamic runtime-context snapshot.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/src/runtime-context.ts` (0.2.3-alpha.2: 159 lines,
// after `101f26de4e` removed `SystemPromptProjection`; the system prompt is now
// admitted through `PromptAssembly::system_updates`).
//
// # Deviations from the TS source, all deliberate
//
// **`createUserMessage` minted a UUID; the port takes an id source.**
// `message.ts:193` stamps every created message with
// `brandString<MessageId>(randomUUID())`, so the TS projection is a pure
// function of its arguments. The port's `@llm.create_user_message` requires the
// caller to supply the identity (`llm/message.mbt`), because the port has no
// UUID source and the chain's test convention is determinism. The projection
// therefore takes a `MessageIdSource`, defaulting to a per-instance counter. The
// identity is invisible to every assertion the specs make — they compare roles,
// content, and surface positions — so the default is not a semantic change: the
// TS uuid is equally opaque.
//
// **`ctx.on('session/event')` is the store's own event feed.** The port's
// session package owns its event feed rather than a context bus
// (`session/session.mbt` file header), so the projection takes the
// `SessionStore` it follows and subscribes through `on_event`, exactly as
// `SessionProjectionRegistry` does. The listener filters on the session it was
// built for, which is what the `subject !== session` guard does. The TS
// disposer the subscription returns has no port; the subscription lasts as long
// as the store, which is the lifetime TS gave it.
//
// **`isOwned` pattern-matches the source.** The port's
// `MessageSource::Named(String, ContextForm)` is matched directly, which is the
// same test with the `kind` tag carried by the variant.
//
// **`deepEqualJson(previous, sections)` is structural equality.** The port
// spells `ContextSnapshotSection` as a value record with `Eq`
// (`llm/message.mbt`), so `sections_equal` compares the recorded contributions
// field by field — the same JSON deep equality without a JSON round trip.
//
// **`/<\/system-reminder\s*>/gi` is a hand-written scan.** MoonBit has no
// regular expressions, so `escape_closing_tags` reproduces the one pattern the
// source uses: a case-insensitive `</system-reminder`, any run of JavaScript
// `\s` code units, then `>`; the replacement inserts a backslash after `<`.
// Only the joined contribution body is escaped, never the framing text, which is
// what `replace` on `body` does upstream.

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
/// The reminder a cleared runtime context is recorded as.
/// Source: `:15` `CLEARED` — the framed text.
pub let cleared_runtime_context : String = "<system-reminder>\nCurrent runtime context: none. Earlier runtime-context snapshots no longer apply.\n</system-reminder>"

///|
/// The introduction a first snapshot carries.
/// Source: `:151-153` — `intro` when `retained === undefined`.
let initial_intro : String = "The following information describes your current session:"

///|
/// The introduction a replacement snapshot carries, including the explicit
/// override of context retained in compaction summaries.
/// Source: `:153-154`.
let update_intro : String = "The following information describes your current session. It replaces earlier versions of this context, including any retained in conversation summaries."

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
/// recognise its own retained snapshots: it compares the message's producer
/// kind, and the pre-step decision may hand back an older snapshot that the
/// freshly projected one has to replace at its accepted position.
pub fn is_runtime_context_message(message : @llm.Message) -> Bool {
  is_owned(message)
}

///|
/// The structured contributions one owned message recorded, when it declared
/// the snapshot form. Source: `:19-22` `sectionsOf`.
///
/// Older snapshots may omit the contributions entirely; those compare as "no
/// recorded sections", so the first update rewrites them.
fn sections_of(message : @llm.Message) -> Array[@llm.ContextSnapshotSection]? {
  match message.source {
    Named(name, Snapshot(sections)) =>
      if name == system_prompt_source {
        Some(sections)
      } else {
        None
      }
    _ => None
  }
}

///|
/// Structural equality of two recorded contribution lists.
/// Source: `:144` `deepEqualJson(previous, sections)`.
fn sections_equal(
  left : Array[@llm.ContextSnapshotSection],
  right : Array[@llm.ContextSnapshotSection],
) -> Bool {
  if left.length() != right.length() {
    return false
  }
  for index in 0..<left.length() {
    if left[index] != right[index] {
      return false
    }
  }
  true
}

///|
/// One surviving runtime-context snapshot: its seq and the contributions it
/// recorded (`None` for a legacy snapshot that predates the structured form).
priv struct RetainedSnapshot {
  seq : @session.SessionSeq
  sections : Array[@llm.ContextSnapshotSection]?
}

///|
/// Tracks the last retained runtime-context snapshot without owning its
/// commit. `restored == false` means no snapshot ever existed; `restored ==
/// true` with `retained == None` means none is retained (a replacement retired
/// it). Source: `:28-40` `RuntimeContextProjection`.
pub struct RuntimeContextProjection {
  /// The newest snapshot still present on the surface, if any.
  ///
  /// Boxed in a `Ref` because the live listener below outlives the
  /// constructor call and must observe the same cell.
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
/// The surviving surface nodes, with a fold failure raised rather than
/// collapsed: `SurfaceManager::nodes` returns the failure as a `Result`.
fn surface_nodes(
  session : @session.Session,
) -> Array[@session.SessionSeq] raise {
  match session.surface().nodes() {
    Ok(nodes) => nodes
    Err(error) => raise error
  }
}

///|
/// JS `\s`: the code units `String.prototype.trim` and the regex escape both
/// treat as whitespace. Reuses the llm package's table shape.
fn is_js_space_unit(unit : UInt16) -> Bool {
  match unit {
    0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 | 0x00A0 | 0x1680 => true
    0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF => true
    other => other >= 0x2000 && other <= 0x200A
  }
}

///|
/// ASCII case folding for the one literal the escape matches.
fn ascii_lower_unit(unit : UInt16) -> UInt16 {
  if unit >= 0x41 && unit <= 0x5A {
    unit + 0x20
  } else {
    unit
  }
}

///|
/// Whether `text` spells `</system-reminder` case-insensitively at `start`.
fn matches_closing_tag(text : String, start : Int) -> Bool {
  let literal = "</system-reminder"
  let end = start + literal.length()
  if end > text.length() {
    return false
  }
  for offset in 0..<literal.length() {
    let actual = match text.get(start + offset) {
      Some(unit) => unit
      None => return false
    }
    let expected = match literal.get(offset) {
      Some(unit) => unit
      None => return false
    }
    if ascii_lower_unit(actual) != ascii_lower_unit(expected) {
      return false
    }
  }
  true
}

///|
/// Escape every case-insensitive `</system-reminder\s*>` closing tag so a
/// contribution cannot terminate the framing. `tag.slice(1)` is the text after
/// `<`, so the replacement is `<` + `\` + that text.
/// Source: `:157-158` — `body.replace(/<\/system-reminder\s*>/gi, tag => ...)`.
fn escape_closing_tags(body : String) -> String {
  let mut out = ""
  let mut index = 0
  let mut emitted = 0
  let length = body.length()
  while index < length {
    if matches_closing_tag(body, index) {
      let mut after = index + "</system-reminder".length()
      while after < length {
        match body.get(after) {
          Some(unit) => if is_js_space_unit(unit) { after += 1 } else { break }
          None => break
        }
      }
      let closes = match body.get(after) {
        Some(unit) => unit == 0x3E
        None => false
      }
      if closes {
        // `<` + `\` + the matched text from its second code unit through `>`.
        out = out +
          body[emitted:index].to_owned() +
          "<\\" +
          body[index + 1:after + 1].to_owned()
        index = after + 1
        emitted = index
        continue
      }
    }
    index += 1
  }
  out + body[emitted:length].to_owned()
}

///|
/// Restore projection state once, then follow authoritative session events.
///
/// - `store` — the session store whose event feed is followed.
/// - `session` — session receiving projected messages.
///
/// Source: `:49-96` `constructor`.
pub fn RuntimeContextProjection::new(
  store : @session.SessionStore,
  session : @session.Session,
  ids? : MessageIdSource,
) -> RuntimeContextProjection raise {
  let retained : Ref[RetainedSnapshot?] = { val: None, }
  let restored : Ref[Bool] = { val: false, }
  // The surface set is read once, then the log is scanned newest first and the
  // first VISIBLE owned snapshot wins. An owned snapshot that a later
  // replacement shadowed marks the projection as "nothing retained" and the
  // scan continues past it.
  let surface = surface_nodes(session)
  let events = session.snapshot_events()
  for index = events.length() - 1; index >= 0; index = index - 1 {
    let event = events[index]
    match event.data {
      UserMessage(message) =>
        if is_owned(message) {
          restored.val = true
          if surface.contains(event.seq) {
            retained.val = Some({
              seq: event.seq,
              sections: sections_of(message),
            })
            break
          }
        }
      _ => ()
    }
  }
  // The live feed. Insertion replaces the retained snapshot; otherwise a
  // replacement surface event citing it retires it.
  store.on_event((subject, event) => {
    if subject.id() != session.id() {
      return
    }
    // The upstream `if`/`else if`: the retirement arm runs for every event the
    // insertion arm did not take, including a user message whose producer is
    // not this plugin.
    let inserted = match event.data {
      UserMessage(message) =>
        if is_owned(message) {
          // A live insertion makes the projection "had a snapshot" exactly as
          // the restore scan does, so the next different contribution is an
          // update rather than a first reminder.
          restored.val = true
          retained.val = Some({
            seq: event.seq,
            sections: sections_of(message),
          })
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
/// Create an uncommitted reminder only when the retained value differs.
/// The first snapshot omits supersession; later snapshots also override facts
/// retained in compaction summaries. Proposals do not advance committed state.
///
/// - `sections` — named contributions that formed the current snapshot.
///
/// Returns a candidate user message, or `None` when no update is needed.
/// Source: `:98-121` `project`.
pub fn RuntimeContextProjection::project(
  self : RuntimeContextProjection,
  sections : Array[@llm.ContextSnapshotSection],
) -> @llm.Message? {
  if !self.restored.val && sections.length() == 0 {
    return None
  }
  let previous = match self.retained.val {
    Some(snapshot) => snapshot.sections
    None => None
  }
  match previous {
    Some(previous) => if sections_equal(previous, sections) { return None }
    None => ()
  }
  let snapshot = if sections.length() == 0 {
    cleared_runtime_context
  } else {
    let bodies : Array[String] = []
    for section in sections {
      bodies.push(section.text)
    }
    let intro = if !self.restored.val { initial_intro } else { update_intro }
    "<system-reminder>\n" +
    intro +
    "\n\n" +
    escape_closing_tags(bodies.join("\n\n")) +
    "\n</system-reminder>"
  }
  Some(
    @llm.create_user_message(
      id=(self.ids)(),
      content=[@llm.Text({ text: snapshot, })],
      source=@llm.Named(system_prompt_source, @llm.Snapshot(sections)),
    ),
  )
}
