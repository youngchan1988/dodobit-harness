// The registration contract: what a contributor supplies, what one assembly
// resolves it to, and the canonical tool ordering applied in between.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/index.ts`
// (the interfaces at `:53-129`, `Config` at `:258-280`, and the ordering
// helpers at `:208-255`).
//
// # Deviations from the TS source, all deliberate
//
// **`text: string | ((context) => string)` becomes a closed enum.** TS accepts
// either a literal or a provider at the same field; a MoonBit value has one
// type, so `PromptText` names both cases and `resolve` is the call the TS
// `typeof text === 'function'` test makes.
//
// **`AssembleContext` loses declaration merging.** TS reopens the interface
// from `dsh-agent` (adding the live `agent`) and from tests (adding arbitrary
// fields). MoonBit has no declaration merging, so the extension slot is an
// explicit `fields` map of JSON values with `AssembleContext::with_field` /
// `AssembleContext::field` as its reader and writer. The TS `signal?:
// AbortSignal` field has no MoonBit counterpart and is dropped: the synchronous
// port has no cancellation to carry, and the one consumer of that signal was
// itself asynchronous.
//
// **`order: number` becomes `Double`.** TS validates `Number.isFinite`, which
// an `Int` cannot express (NaN is representable only in a floating type), so
// the field keeps the double and `is_finite_order` is that check.
//
// **`structuredClone(parameters)` becomes `snapshot_json_value`.** Phase 1
// delivered the JSON deep copy as the port's clone, and the parameters of a
// tool schema are lossless JSON by construction.
//
// **Stable sorting is explicit.** TS relies on `Array.prototype.sort` being
// stable (ES2019) for both the equal-order context join and the equal-name tool
// sort. `stable_sort_by` below is the port's own insertion sort, so the
// guarantee is stated in this package rather than inherited from the runtime.
//
// **Thrown `Error`s become `Err(String)`.** `toolOrder` validation, the
// reserved-name rejection, and the unknown-name rejection all throw in TS; the
// port keeps the message and returns it, as the scope store does for its own
// diagnostics.
//
// **Interface extension becomes two records.** TS declares `PromptAssembly
// extends PromptPresentation` (`index.ts:125-137`), so the waterfall listener
// receives the narrower presentation while `assemble` returns the wider
// assembly. MoonBit has no interface inheritance, so `PromptPresentation`
// repeats the section, context, and variable fields and `PromptAssembly` adds
// `tools`. The waterfall payload is the separate `PromptPresentation` value:
// a listener cannot read or contribute tool declarations because that type has
// no such field — the "tool declarations remain provider-owned" contract is
// enforced by the type rather than by a runtime absence check.
// `PromptAssembly::from_presentation` is the TS `{ ...transformed, tools }`.
//
// **The admission seam is explicit.** `AssembleContext` carries the optional
// `session` (the TS `session?: Session`), and `PromptAssembly` carries
// `system_updates : (Bool) -> Result[Array[SystemUpdate], String]`. The TS
// callback is total; the port reads the Session surface and the projection cell
// through fallible APIs, so the failure is part of the type. `SystemUpdate`
// spells the TS `SurfaceIntent<'system/message'>` as the `(op, source seqs)`
// pair `Session::append` takes, and the two constructors state the only two
// shapes admission produces (append, or replace one surviving node).
//
// **`AssembledSection.order` is required, not optional.** After the
// 0.2.3-alpha.2 sync a waterfall-contributed section must state its placement,
// because admission sorts the post-waterfall presentation canonically before
// comparing it with committed state. `complete`, `replacement`, and `retire`
// are the admission attributes `PromptSection` supplies.

///|
/// Merge-extensible context for one prompt assembly.
/// Source: `index.ts:42-50` `AssembleContext`.
pub(all) struct AssembleContext {
  /// Scope whose providers and waterfall listeners participate. When absent,
  /// only global providers and subject-less listeners participate.
  scope : @scope.ScopeKey?
  /// Session receiving system updates; omission produces a registry-only
  /// presentation. Source: `index.ts:52-53` — the `session?: Session` field.
  session : @session.Session?
  /// The port's extension slot — see the file header. Keys are the TS
  /// interface's added fields (`agent`, and whatever a test smuggles through).
  fields : Map[String, Json]
  /// Step-owned tool declarations, when the caller resolved this step's tool
  /// set. Upstream adds `toolSet?: ResolvedToolSet` to `AssembleContext` by
  /// module augmentation (`index.ts:19-24`, `9d0c97b9d2`); the port cannot
  /// augment a struct across packages, so the caller supplies the already
  /// filtered provider result as a thunk instead. The tool registry's provider
  /// prefers it over re-resolving the scope, so admission decided before
  /// assembly governs this step's declared schemas.
  tool_provider : (() -> ToolProviderResult)?
}

///|
/// A bare assembly context: no scope, no extension fields.
/// Source: `index.ts:614` — `assemble(context: AssembleContext = {})`.
pub fn AssembleContext::none() -> AssembleContext {
  { scope: None, session: None, fields: Map([]), tool_provider: None, }
}

///|
/// An assembly context addressing one scope.
/// Source: `index.ts:614` — `assemble({ scope })`.
pub fn AssembleContext::for_scope(scope : @scope.ScopeKey) -> AssembleContext {
  { scope: Some(scope), session: None, fields: Map([]), tool_provider: None, }
}

///|
/// This context addressing the Session that receives this assembly's system
/// updates.
/// Source: `index.ts:614` — `assemble({ ...context, session })`, whose
/// `systemUpdates()` later compares the captured sections with that log.
pub fn AssembleContext::with_session(
  self : AssembleContext,
  session : @session.Session,
) -> AssembleContext {
  {
    scope: self.scope,
    session: Some(session),
    fields: self.fields,
    tool_provider: self.tool_provider,
  }
}

///|
/// This context with one extension field set, as a fresh value.
/// Source: `index.ts:42-50` — the fields declaration merging would have added.
/// The map is copied so two contexts never share an extension slot.
pub fn AssembleContext::with_field(
  self : AssembleContext,
  name : String,
  value : Json,
) -> AssembleContext {
  let fields : Map[String, Json] = Map([])
  for entry in map_entries(self.fields) {
    fields[entry.0] = entry.1
  }
  fields[name] = value
  {
    scope: self.scope,
    session: self.session,
    fields,
    tool_provider: self.tool_provider,
  }
}

///|
/// This context with the step's tool declarations supplied by its caller.
/// Source: `index.ts:19-24` — the augmented `toolSet` field.
pub fn AssembleContext::with_tool_provider(
  self : AssembleContext,
  provider : () -> ToolProviderResult,
) -> AssembleContext {
  {
    scope: self.scope,
    session: self.session,
    fields: self.fields,
    tool_provider: Some(provider),
  }
}

///|
/// Read one extension field.
/// Source: `index.ts:42-50` — a property read on the merge-extended interface.
pub fn AssembleContext::field(self : AssembleContext, name : String) -> Json? {
  self.fields.get(name)
}

///|
/// Read one extension field as a string, `None` when absent or not a string.
pub fn AssembleContext::string_field(
  self : AssembleContext,
  name : String,
) -> String? {
  match self.fields.get(name) {
    Some(Json::String(value)) => Some(value)
    _ => None
  }
}

///|
/// A section or context body: literal text, or a provider evaluated at each
/// assembly.
/// Source: `index.ts:66` and `:83` — `string | ((context: AssembleContext) => string)`.
pub(all) enum PromptText {
  /// Text used verbatim; it may still reference `{{variable}}`s.
  Static(String)
  /// Text resolved from the current assembly context.
  Dynamic((AssembleContext) -> String)
}

///|
/// Resolve this body against one assembly context.
/// Source: `index.ts:662` / `:383` — the `typeof text === 'function'` branch.
pub fn PromptText::resolve(
  self : PromptText,
  context : AssembleContext,
) -> String {
  match self {
    Static(text) => text
    Dynamic(provider) => provider(context)
  }
}

///|
/// One contributed section of the system prompt (registry input).
/// Source: `index.ts:53-77` `PromptSection`.
pub(all) struct PromptSection {
  /// Logical source name. The nearest scope and the latest registration in
  /// that scope win; disposal reveals the next live definition.
  /// Source: `index.ts:53-56`.
  name : String
  /// Sections are concatenated in ascending order. Equal orders use code-unit
  /// name order.
  order : Double
  /// Static text or a provider evaluated at each assembly, only while this
  /// registration is effective.
  text : PromptText
  /// Whether to interpolate prompt variables. `None` defaults to yes; `Some(false)`
  /// preserves literal text.
  interpolate : Bool?
  /// Treat this contribution as the complete system prompt. Assembly still runs
  /// the cooperative waterfall so tools, contexts, and variables can be
  /// resolved, then restores this exact section as the sole prompt section.
  /// More than one effective complete section makes assembly fail.
  complete : Bool?
  /// Optional notice before changed text; blank text suppresses the notice.
  /// Source: `index.ts:88-89`.
  replacement : String?
  /// Literal notice, nonempty after trimming, sent when no visible
  /// registration remains to Sessions that previously admitted this name.
  /// Source: `index.ts:90-96`.
  retirement : String?
}

///|
/// The entries of a map, in its insertion order.
/// Source: `index.ts:652` / `:670` — `[...map.values()]`, whose order is the
/// map's own: the ported `Map` keeps insertion order, so this is the same list.
fn[K : Eq + Hash, V] map_entries(map : Map[K, V]) -> Array[(K, V)] {
  let entries : Array[(K, V)] = []
  for key in map.keys().to_array() {
    match map.get(key) {
      Some(value) => entries.push((key, value))
      None => ()
    }
  }
  entries
}

///|
/// Build a section; `interpolate` and `complete` default to absent.
/// Source: `index.ts:53-77` — the two optional fields the TS interface declares.
pub fn PromptSection::new(
  name : String,
  order : Double,
  text : PromptText,
  interpolate? : Bool,
  complete? : Bool,
  replacement? : String? = None,
  retirement? : String? = None,
) -> PromptSection {
  { name, order, text, interpolate, complete, replacement, retirement, }
}

///|
/// Dynamic model context materialized as a durable user-role snapshot.
/// Source: `index.ts:79-87` `PromptContext`.
pub(all) struct PromptContext {
  /// Unique name — a duplicate registration is rejected (see
  /// `SystemPrompt::context`).
  name : String
  /// Contexts are joined in ascending order. Equal orders keep registration
  /// order — see the file header on stable sorting.
  order : Double
  /// Static text or a provider evaluated at assembly and admission refresh.
  /// Empty text contributes nothing.
  text : PromptText
  /// Whether to interpolate prompt variables. `None` defaults to yes;
  /// `Some(false)` preserves literal text.
  interpolate : Bool?
  /// Keep this operational context when optional runtime context is disabled.
  required : Bool?
}

///|
/// Build a context contribution; `interpolate` and `required` default to
/// absent.
/// Source: `index.ts:79-87` — the two optional fields the TS interface declares.
pub fn PromptContext::new(
  name : String,
  order : Double,
  text : PromptText,
  interpolate? : Bool,
  required? : Bool,
) -> PromptContext {
  { name, order, text, interpolate, required, }
}

///|
/// One section of an assembly: `PromptSection` with its text resolved.
/// Source: `index.ts:93-98` `AssembledSection`.
pub(all) struct AssembledSection {
  /// The contributing section's unique name.
  name : String
  /// This contribution exclusively supersedes earlier system-prompt sections
  /// from admission onward.
  complete : Bool?
  /// Placement retained for canonical history reconstruction.
  order : Double
  /// The resolved (but not yet interpolated) section text.
  text : String
  /// Whether to interpolate prompt variables. `None` defaults to yes.
  interpolate : Bool?
  /// Notice preceding an ordinary update to this section.
  replacement : String?
  /// This literal text retires a disposed registration.
  retire : Bool
}

///|
/// One resolved dynamic context contribution.
/// Source: `index.ts:103-107` `AssembledContext`.
pub(all) struct AssembledContext {
  /// The contributing context's unique name.
  name : String
  /// The resolved text before variable interpolation.
  text : String
  /// Whether to interpolate prompt variables. `None` defaults to yes;
  /// `Some(false)` preserves literal text.
  interpolate : Bool?
}

///|
/// Tool schemas visible in one assembly and their pre-restriction name set.
/// Source: `index.ts:113-117` `ToolProviderResult`.
pub(all) struct ToolProviderResult {
  /// The schemas this provider contributes to THIS assembly.
  schemas : Array[@llm.ToolSchema]
  /// The pre-restriction name universe for config validation. `None` defaults
  /// to the schemas' own names.
  known_names : Array[String]?
  /// A rejection this provider reports instead of a contribution, which fails
  /// the whole assembly with this message.
  ///
  /// TS declares no such field: a provider THROWS and the throw propagates out
  /// of `assemble`, which is how `dsh-tools` reports a non-native presentation
  /// mode with no PTC runtime (`tools/index.ts:1030-1036`) or a runtime
  /// language with no SDK renderer (`:1032`). `ToolProvider` is a plain
  /// function here, so the port carries the same failure back as data and
  /// `assemble` raises it — otherwise a misconfigured registry would assemble
  /// a silently degraded prompt, which is the outcome those checks exist to
  /// prevent.
  failure : String?
}

///|
/// Build a provider result; `known_names` and `failure` default to absent.
/// Source: `index.ts:113-117`, plus the port's failure slot (see `failure`).
pub fn ToolProviderResult::new(
  schemas : Array[@llm.ToolSchema],
  known_names? : Array[String],
  failure? : String,
) -> ToolProviderResult {
  { schemas, known_names, failure, }
}

///|
/// Prompt text contributions the assembly waterfall may transform. Sections and
/// contexts remain uninterpolated until rendered; tool declarations are owned by
/// their providers.
/// Source: `index.ts:125-130` `PromptPresentation`.
pub(all) struct PromptPresentation {
  sections : Array[AssembledSection]
  contexts : Array[AssembledContext]
  /// Registered variables. `Some(value)` is the value for this assembly;
  /// `None` is "registered, but no value here", which rendering a reference to
  /// it then rejects. An absent key is an unregistered name.
  variables : Map[String, String?]
}

///|
/// Build an empty presentation.
/// Source: `agent-loop/tests/loop.spec.ts:628` — the shape a short-circuiting
/// listener returns.
pub fn PromptPresentation::empty() -> PromptPresentation {
  { sections: [], contexts: [], variables: Map([]), }
}

///|
/// Completed model input: the presentation plus provider-owned tool
/// declarations in canonical order.
/// Source: `index.ts:132-137` `PromptAssembly`. The providers contribute the
/// fields declared here, so no extension slot is needed.
pub(all) struct PromptAssembly {
  sections : Array[AssembledSection]
  contexts : Array[AssembledContext]
  tools : Array[@llm.ToolSchema]
  /// Registered variables, as described on `PromptPresentation::variables`.
  variables : Map[String, String?]
  /// Compare the captured sections with the Session's committed state at the
  /// time of the call. Append the returned writes in order, without yielding,
  /// before each model attempt. A retry returns only the rebuild that
  /// compaction requires; an assembly without a Session returns none.
  /// Source: `index.ts:139-147` — `systemUpdates(retry)`.
  system_updates : (Bool) -> Result[Array[SystemUpdate], String]
}

///|
/// One `system/message` write that admits captured sections into a Session.
/// Source: `index.ts:171-175` `SystemUpdate`.
pub(all) struct SystemUpdate {
  /// The rendered prompt, a rebuilt head, or an empty cleanup message.
  message : @llm.Message
  /// Where the new node lands.
  op : @session.SurfaceOp
  /// Surviving nodes this write cites, when it replaces rather than appends.
  source_event_seqs : Array[@session.SessionSeq]?
}

///|
/// A write that appends a new system node.
/// Source: `index.ts:1042` — `{ message, intent: { surfaceOp: 'append' } }`.
pub fn SystemUpdate::append(message : @llm.Message) -> SystemUpdate {
  { message, op: @session.Append, source_event_seqs: None, }
}

///|
/// A write that replaces exactly one surviving system node.
/// Source: `index.ts:1051-1054` — the `replace` intent with its cited event.
pub fn SystemUpdate::replace(
  message : @llm.Message,
  seq : @session.SessionSeq,
) -> SystemUpdate {
  { message, op: @session.Replace(seq, seq), source_event_seqs: Some([seq]), }
}

///|
/// Attach provider-ordered tool declarations to a transformed presentation.
/// Source: `index.ts:686` — `{ ...transformed, tools }`.
pub fn PromptAssembly::from_presentation(
  presentation : PromptPresentation,
  tools : Array[@llm.ToolSchema],
) -> PromptAssembly {
  {
    sections: presentation.sections,
    contexts: presentation.contexts,
    tools,
    variables: presentation.variables,
    system_updates: fn(_retry) { Ok([]) },
  }
}

///|
/// Plugin config: the deployment-authored fragment of the system prompt.
/// Source: `index.ts:258-280` `Config` plus the schemastery defaults at
/// `:437-444`. TS omits `toolOrder` to mean lexicographic order; `None` is that
/// omission (an explicit empty list is *not* the same — it lacks the rest
/// marker and is rejected at load).
pub(all) struct PromptConfig {
  /// Include the fixed DeepSeek Harness identity before the deployment persona.
  include_harness_identity : Bool
  /// Include optional runtime-context snapshots in model history; required
  /// context remains.
  include_runtime_context : Bool
  /// Deployment-wide persona prefix template before first-party guidance.
  persona_prefix : String
  /// Persona suffix template after first-party guidance.
  persona_suffix : String
  /// Model-facing tool names in order, with `tool_order_rest` exactly once.
  tool_order : Array[String]?
}

///|
/// The schema defaults: both inclusions on, both personas empty, no tool order.
/// Source: `index.ts:407-414` — `Config` as the plugin loads it with no input.
pub fn PromptConfig::new() -> PromptConfig {
  {
    include_harness_identity: true,
    include_runtime_context: true,
    persona_prefix: "",
    persona_suffix: "",
    tool_order: None,
  }
}

///|
/// Whether an order is finite — neither NaN nor an infinity.
/// Source: `index.ts:479` `Number.isFinite(section.order)`.
pub fn is_finite_order(order : Double) -> Bool {
  !order.is_nan() && !order.is_inf()
}

///|
/// Code-unit name comparison — locale-independent, so the order is identical
/// on every machine.
/// Source: `index.ts:243-245` `compareNames` — `a < b ? -1 : a > b ? 1 : 0`.
///
/// This is written out rather than using MoonBit's `<` on `String`, because the
/// two orders differ: MoonBit compares by length first and only then
/// code-unit-wise, so `"zulu" < "alpha"` holds there while JS — and therefore
/// the TS original — puts `"alpha"` first. The spec pins the JS answer
/// (`system-prompt.spec.ts:188-195`, `tool-order.spec.ts:27`), so the scan is
/// explicit: compare unit by unit, and a proper prefix sorts first.
pub fn compare_names(left : String, right : String) -> Int {
  let left_length = left.length()
  let right_length = right.length()
  let shared = if left_length < right_length {
    left_length
  } else {
    right_length
  }
  let mut index = 0
  while index < shared {
    let left_unit = left[index].to_int()
    let right_unit = right[index].to_int()
    if left_unit != right_unit {
      return if left_unit < right_unit { -1 } else { 1 }
    }
    index = index + 1
  }
  if left_length < right_length {
    -1
  } else if left_length > right_length {
    1
  } else {
    0
  }
}

///|
/// Three-way comparison of two orders.
/// Source: `index.ts:249` — `a.order - b.order` read as a sign.
fn compare_doubles(left : Double, right : Double) -> Int {
  if left < right {
    -1
  } else if left > right {
    1
  } else {
    0
  }
}

///|
/// Sort a copy of `array` by `compare`, keeping the relative order of equal
/// elements. Insertion sort is enough for the handful of entries one assembly
/// holds, and it states the stability the TS call sites take from ES2019
/// (`index.ts:652`, `:672`).
pub fn[T] stable_sort_by(array : Array[T], compare : (T, T) -> Int) -> Array[T] {
  let sorted : Array[T] = []
  for item in array {
    let mut index = sorted.length()
    while index > 0 && compare(sorted[index - 1], item) > 0 {
      index = index - 1
    }
    sorted.insert(index, item)
  }
  sorted
}

///|
/// Validate duplicate names and the required `tool_order_rest` marker.
/// Registered names are checked later, at assembly, because plugins have not
/// loaded yet.
/// Source: `index.ts:208-219` `validateToolOrder`.
pub fn validate_tool_order(
  tool_order : Array[String]?,
) -> Result[Array[String]?, String] {
  match tool_order {
    None => Ok(None)
    Some(names) => {
      let seen : Map[String, Unit] = Map([])
      for name in names {
        if seen.contains(name) {
          return Err("toolOrder lists \"" + name + "\" more than once")
        }
        seen[name] = ()
      }
      if !seen.contains(tool_order_rest) {
        return Err(
          "toolOrder must contain the \"" +
          tool_order_rest +
          "\" rest entry (where unlisted tools are inserted)",
        )
      }
      Ok(Some(names))
    }
  }
}

///|
/// Apply the configured tool order, inserting unlisted tools lexicographically
/// at `tool_order_rest`. Unknown configured names fail; known but restricted
/// names may be absent.
/// Source: `index.ts:226-240` `orderTools`.
pub fn order_tools(
  tools : Array[@llm.ToolSchema],
  tool_order : Array[String]?,
  known_names : Map[String, Unit],
) -> Result[Array[@llm.ToolSchema], String] {
  let mut reserved = false
  for tool in tools {
    if tool.name == tool_order_rest {
      reserved = true
    }
  }
  if reserved {
    return Err(
      "tool provider returned reserved tool name \"" +
      tool_order_rest +
      "\" (reserved for toolOrder's rest entry)",
    )
  }
  let names = match tool_order {
    None => return Ok(stable_sort_by(tools, compare_tool_names))
    Some(names) => names
  }
  let unknown : Array[String] = []
  for name in names {
    if name != tool_order_rest && !known_names.contains(name) {
      unknown.push(name)
    }
  }
  if unknown.length() > 0 {
    let quoted : Array[String] = []
    for name in unknown {
      quoted.push("\"" + name + "\"")
    }
    let sorted_known = known_names.keys().to_array()
    let sorted_known = stable_sort_by(sorted_known, compare_names)
    return Err(
      "toolOrder lists unregistered tool" +
      (if unknown.length() > 1 { "s " } else { " " }) +
      quoted.join(", ") +
      "; known tools: " +
      (if sorted_known.length() > 0 {
        sorted_known.join(", ")
      } else {
        "(none)"
      }),
    )
  }
  let listed : Map[String, Unit] = Map([])
  for name in names {
    listed[name] = ()
  }
  let rest : Array[@llm.ToolSchema] = []
  for tool in tools {
    if !listed.contains(tool.name) {
      rest.push(tool)
    }
  }
  let rest = stable_sort_by(rest, compare_tool_names)
  let ordered : Array[@llm.ToolSchema] = []
  for name in names {
    if name == tool_order_rest {
      ordered.append(rest)
    } else {
      for tool in tools {
        if tool.name == name {
          ordered.push(tool)
        }
      }
    }
  }
  Ok(ordered)
}

///|
/// Order tool schemas lexicographically by name.
/// Source: `index.ts:253-255` `compareToolNames`.
fn compare_tool_names(left : @llm.ToolSchema, right : @llm.ToolSchema) -> Int {
  compare_names(left.name, right.name)
}

///|
/// Whether one UTF-16 code unit is JavaScript's `String.prototype.trim`
/// whitespace: the WhiteSpace and LineTerminator productions of ES2015+.
/// Source: `index.ts` `renderPrompt`/`admission.ts` `.trim()`; the sets are the
/// ones `llm/message.mbt` carries for `extractTextContent`.
fn is_js_whitespace_unit(unit : UInt16) -> Bool {
  match unit {
    0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 | 0x00A0 | 0x1680 => true
    0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF => true
    other => other >= 0x2000 && other <= 0x200A
  }
}

///|
/// Trim every JavaScript `String.prototype.trim` whitespace code unit from
/// both ends. MoonBit's `String::trim` removes ASCII whitespace only, so the
/// port scans the ES sets explicitly; `llm`'s identical helper is
/// package-private.
fn js_trim(text : String) -> String {
  let length = text.length()
  let mut start = 0
  while start < length {
    match text.get(start) {
      Some(unit) => if is_js_whitespace_unit(unit) { start += 1 } else { break }
      None => break
    }
  }
  let mut end = length
  while end > start {
    match text.get(end - 1) {
      Some(unit) => if is_js_whitespace_unit(unit) { end -= 1 } else { break }
      None => break
    }
  }
  text[start:end].to_owned()
}
