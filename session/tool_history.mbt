// Stateful reconstruction of historical tool definitions for request
// projection.
//
// Ported from deepseek-harness `packages/core/session/src/tool-history.ts`
// (75 lines).
//
// Deviations from the TS source:
// - `deepFreeze` has no counterpart (see `util/values.mbt`): the TS hands out
//   the frozen `history` object and re-freezes a fresh one on every update, so
//   an old snapshot can never observe a later push. The port instead caches
//   the last snapshot and hands out DEEP COPIES of it: `snapshot()` rebuilds
//   the copies only after `apply` dirtied the projection, so two consecutive
//   reads with no intervening event return the same value, and a caller can
//   never reach the projection's own arrays.
// - Upstream detects a changed retained definition with
//   `JSON.stringify(before) !== JSON.stringify(tool)` over every field,
//   including `deferLoading`. `same_tool_schema` (`types.mbt`) compares the
//   canonical name/description/parameters text only, so the port ANDs it with
//   a `defer_loading` flag comparison — the same field set the TS stringifies.
// - TS `Map`/`Set` become the port's `Map` carriers: `headers` keyed by
//   `SessionSeq`, `available` a `Map[String, Unit]`, and `declared` a
//   `Map[String, ToolSchema]`. Insertion order is not observed anywhere: the
//   fold reads `declared` only for membership-plus-lookup, and `available`
//   only for membership.

///|
/// Folds committed headers and developer messages independently of model
/// capability. Source: `tool-history.ts:6` `ToolHistoryProjection`.
pub(all) struct ToolHistoryProjection {
  /// Historical declarations indexed by the header sequence referenced by
  /// additions.
  priv headers : Map[SessionSeq, Array[@llm.ToolSchema]]
  /// Definitions retained in the current declaration series, including
  /// removed tools.
  priv mut declared : Map[String, @llm.ToolSchema]
  /// Active definitions from the latest request header.
  priv mut active : Array[@llm.ToolSchema]
  /// Active names reconstructed from the baseline and recorded updates.
  priv mut available : Map[String, Unit]
  /// Header that starts the current declaration series; `None` before the
  /// first header.
  priv mut baseline_seq : SessionSeq?
  /// The current series' declarations and resolved updates. Replaced (never
  /// mutated in place) so a cached snapshot stays valid.
  priv mut history : @llm.ToolHistory
  /// Whether an `apply` since the last `snapshot` invalidated the cache.
  priv mut dirty : Bool
  /// The last hand-out snapshot; rebuilt only while `dirty`.
  priv mut snapshot_cache : @llm.ToolHistory?
}

///|
/// An empty projection. Source: `tool-history.ts:6` field initializers.
pub fn ToolHistoryProjection::new() -> ToolHistoryProjection {
  {
    headers: Map([]),
    declared: Map([]),
    active: [],
    available: Map([]),
    baseline_seq: None,
    history: { tools: [], updates: [], },
    dirty: true,
    snapshot_cache: None,
  }
}

///|
/// Whether one retained name now carries a different definition — the
/// redeclaration that forfeits prefix reuse. Source: `tool-history.ts:34` —
/// the `JSON.stringify(before) !== JSON.stringify(tool)` comparison; see the
/// file header for the field set.
fn schema_changed(before : @llm.ToolSchema, after : @llm.ToolSchema) -> Bool {
  !same_tool_schema(before, after) ||
  before.defer_loading != after.defer_loading
}

///|
/// Copy one update record, detaching its additions array.
fn copy_update(update : @llm.ToolHistoryUpdate) -> @llm.ToolHistoryUpdate {
  { message_id: update.message_id, additions: update.additions.copy(), }
}

///|
/// Consume the next committed event in log order.
/// @param event - a session event, including inherited events during
///   restoration.
/// Source: `tool-history.ts:27` `apply`.
pub fn ToolHistoryProjection::apply(
  self : ToolHistoryProjection,
  event : SessionEvent,
) -> Unit raise SessionError {
  match event.data {
    RequestHeader(data) => {
      let tools = match data.header.tools {
        None => []
        Some(tools) => tools
      }
      self.headers[event.seq] = tools
      // A retained name cannot acquire a different definition without losing
      // prefix reuse; an unchanged restored name is re-offered by its
      // recorded addition.
      let mut redeclared = false
      for tool in tools {
        match self.declared.get(tool.name) {
          Some(before) => if schema_changed(before, tool) { redeclared = true }
          None => ()
        }
      }
      if self.baseline_seq is None ||
        data.reason is Series ||
        data.starts_series ||
        redeclared {
        self.baseline_seq = Some(event.seq)
        self.declared = Map([])
        for tool in tools {
          self.declared[tool.name] = tool
        }
        self.history = { tools, updates: [], }
        self.available = Map([])
        for tool in tools {
          self.available[tool.name] = ()
        }
      }
      self.active = tools
      self.dirty = true
    }
    DeveloperMessage(data) => {
      let definitions = match data.header_seq {
        None => None
        Some(header_seq) => self.headers.get(header_seq)
      }
      let additions : Array[@llm.ToolSchema] = []
      for block in data.message.content {
        match block {
          @llm.ToolAddition(tool_name) => {
            let definition = match definitions {
              None => None
              Some(tools) => {
                let mut found : @llm.ToolSchema? = None
                for tool in tools {
                  if tool.name == tool_name {
                    found = Some(tool)
                    break
                  }
                }
                found
              }
            }
            match definition {
              Some(tool) => additions.push(tool)
              None =>
                raise Rejected(
                  "tool history: missing definition for \{tool_name}",
                )
            }
          }
          _ => ()
        }
      }
      for tool in additions {
        self.declared[tool.name] = tool
      }
      for block in data.message.content {
        match block {
          @llm.ToolAddition(tool_name) => self.available[tool_name] = ()
          @llm.ToolRemoval(tool_name) => self.available.remove(tool_name)
          _ => ()
        }
      }
      let updates : Array[@llm.ToolHistoryUpdate] = []
      for update in self.history.updates {
        updates.push(update)
      }
      updates.push({ message_id: data.message.id, additions, })
      self.history = { tools: self.history.tools, updates, }
      self.dirty = true
    }
    _ => ()
  }
}

///|
/// Read an immutable snapshot; subsequent events do not mutate it.
/// @returns initial declarations and historically resolved additions for the
///   current series.
/// Source: `tool-history.ts:64` `snapshot`.
pub fn ToolHistoryProjection::snapshot(
  self : ToolHistoryProjection,
) -> @llm.ToolHistory {
  let complete = self.active.length() == self.available.length() &&
    self.active.all(fn(tool) { self.available.contains(tool.name) })
  if !complete {
    // Sessions written before tool-update emission have headers without
    // matching updates: fall back to the complete active declarations. The
    // internal series history is deliberately NOT replaced — a later update
    // resumes it, as upstream's does.
    let fallback : @llm.ToolHistory = {
      tools: self.active.copy(),
      updates: [],
    }
    self.snapshot_cache = Some(fallback)
    self.dirty = false
    return fallback
  }
  if self.dirty || self.snapshot_cache is None {
    let updates : Array[@llm.ToolHistoryUpdate] = []
    for update in self.history.updates {
      updates.push(copy_update(update))
    }
    self.snapshot_cache = Some({ tools: self.history.tools.copy(), updates, })
    self.dirty = false
  }
  match self.snapshot_cache {
    Some(snapshot) => snapshot
    None => abort("unreachable: snapshot cache just filled")
  }
}
