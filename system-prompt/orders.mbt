// The centrally allocated prompt placements, and the names two compositions
// must agree on to replace rather than duplicate a slot.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/index.ts`
// (`SECTION_ORDERS` at `:125-160`, `CONTEXT_ORDERS` at `:165-169`, the two
// exported section names at `:180` and `:183`, and `TOOL_ORDER_REST` at `:192`).
//
// Deviations from the TS source:
// - `keyof typeof SECTION_ORDERS` is a string-literal union in TS, so
//   `getSectionOrder(name)` is checked at the call site. The port keys the same
//   tables by `String` and answers `None` for an unknown name, because a
//   MoonBit enum would have to be restated at every call site that already
//   holds the name as data (`section_order_names` is the enumeration).
// - The TS tables are frozen module-level objects; the port's `Map` is
//   insertion-ordered and written once at initialization.

///|
/// The deployment persona prefix's section name.
/// Source: `index.ts:180` `PERSONA_PREFIX_SECTION` — exported because a
/// composition can replace this slot, and both sides naming the same section is
/// what makes the replacement work rather than duplicate.
pub let persona_prefix_section : String = "deployment:persona-prefix"

///|
/// Deployment persona suffix section name shared by global and scoped
/// contributions.
/// Source: `index.ts:183` `PERSONA_SUFFIX_SECTION`.
pub let persona_suffix_section : String = "deployment:persona-suffix"

///|
/// The harness identity section name owned by the plugin itself.
/// Source: `index.ts:428` — registered by the constructor, so a deployment
/// cannot name it and the duplicate check is what keeps one owner.
pub let harness_identity_section : String = "harness:identity"

///|
/// The prompt text of the harness identity section.
/// Source: `index.ts:430`.
pub let harness_identity_text : String = "You are an AI agent powered by DeepSeek Harness."

///|
/// Reserved tool-order marker for unlisted tools.
/// Source: `index.ts:192` `TOOL_ORDER_REST`.
pub let tool_order_rest : String = "<unlisted-tools>"

///|
/// Every centrally allocated prompt-section position, in the order the TS
/// object declares them.
/// Source: `index.ts:125-160`.
let section_orders : Map[String, Int] = Map([
  ("HARNESS_IDENTITY", -1000),
  ("DEPLOYMENT_PERSONA_PREFIX", 0),
  ("PLAN_POLICY", 500),
  ("TEAM_POLICY", 600),
  ("PTC_ONLY", 800),
  ("FILE_REFERENCE", 900),
  ("TOOL_BASH", 1000),
  ("TOOL_PWSH", 1010),
  ("TOOL_READ", 1100),
  ("TOOL_WRITE", 1200),
  ("TOOL_EDIT", 1300),
  ("TOOL_GLOB", 1400),
  ("TOOL_GREP", 1500),
  ("TOOL_JOBS", 1600),
  ("TOOL_PTY", 1700),
  ("TOOL_WEB_SEARCH", 2000),
  ("TOOL_WEB_FETCH", 2100),
  ("TOOL_LSP", 2200),
  ("TOOL_SESSION_QUERY", 2300),
  ("TOOL_GOAL", 2400),
  ("TOOL_CORDIS", 2500),
  ("TOOL_WORKFLOW", 2600),
  ("TOOL_RALPH", 2700),
  ("TOOL_SUBAGENT", 2800),
  ("TOOL_REPORT", 2900),
  ("TOOL_COMPUTER_USE", 3000),
  ("MCP_SERVERS", 3100),
  ("TOOLS_SDK", 5000),
  ("DELIVERABLE_FILE_REFERENCES", 9000),
  ("STRUCTURED_OUTPUT", 9900),
  ("HARNESS_SOURCE", 10000),
  ("WEB_SURFACE", 10100),
  ("DEPLOYMENT_PERSONA_SUFFIX", 10200),
])

///|
/// Every centrally allocated runtime-context position, in declaration order.
/// Source: `index.ts:165-169`.
let context_orders : Map[String, Int] = Map([
  ("SANDBOX_POLICY", 110),
  ("APPROVAL_POLICY", 115),
  ("SUBAGENT_DELEGATION", 120),
])

///|
/// Every prompt-section placement name, in declaration order.
/// Source: `index.ts:125-160` — the enumeration `keyof typeof` gives TS.
pub fn section_order_names() -> Array[String] {
  section_orders.keys().to_array()
}

///|
/// Every runtime-context placement name, in declaration order.
/// Source: `index.ts:165-169`.
pub fn context_order_names() -> Array[String] {
  context_orders.keys().to_array()
}

///|
/// Resolve the centrally owned placement of a repository prompt section, or
/// `None` for a name the table does not declare.
/// Source: `index.ts:471-473` `getSectionOrder`.
pub fn section_order(name : String) -> Int? {
  section_orders.get(name)
}

///|
/// Resolve the centrally owned placement of a repository runtime context, or
/// `None` for a name the table does not declare.
/// Source: `index.ts:480-482` `getContextOrder`.
pub fn context_order(name : String) -> Int? {
  context_orders.get(name)
}
