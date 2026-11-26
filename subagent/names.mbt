// Model-facing agent names and sibling-name admission.
//
// Ported from deepseek-harness `packages/subagent/subagent/src/names.ts`
// (113 lines, added in 0.2.2-alpha.2): the root name at `:13`, the name
// grammar at `:16-29`, `joinAgentPath` at `:31-42`, and
// `SiblingNameReservations` at `:65-113` including the 0.2.3-alpha.2 release
// guard.
//
// # Deviations from the TS source, all deliberate
//
// **The pending set is keyed by the creator's Session id, not the exact
// `Agent` object.** `WeakMap`/object-keyed identity collapses to an id-keyed
// `Map` (chain theme 5); the runtime admits only the exact live creator, so
// its durable Session id names the same creator.
//
// **Release reports whether the name was still held.** TS's `release()`
// returns `void`; the port returns `Bool` so a caller can observe a repeated
// release without asserting on side effects. The "a stale release must not
// drop a newer reservation" guard is kept: each creator keeps one mutable set,
// and a release only removes its own name.
//
// **`agentAddress` and `parentAgentPath` are omitted.** Voice and addressing
// (`namesOf`) belong to the async manager, which the port does not have; the
// discovery path joins names with `joinAgentPath` alone, and the root row
// spells `lead` directly.
//
// `isAgentName` stays package-internal, matching the TS entry point that
// exports only `ROOT_AGENT_NAME`.

///|
/// The root agent's fixed name; no child may take it.
/// Source: `names.ts:13`.
pub let root_agent_name : String = "lead"

///|
/// Whether a string is a valid child name: 1-32 lower-case letters, digits, or
/// hyphens starting with a letter, other than `lead`.
/// Source: `names.ts:25-27` `isAgentName`.
fn is_agent_name(value : String) -> Bool {
  if value == root_agent_name {
    return false
  }
  match value.get_char(0) {
    Some(first) => if first < 'a' || first > 'z' { return false }
    None => return false
  }
  let mut length = 0
  for char in value.iter() {
    length = length + 1
    if length > 32 {
      return false
    }
    if char != '-' &&
      !(char >= 'a' && char <= 'z') &&
      !(char >= '0' && char <= '9') {
      return false
    }
  }
  true
}

///|
/// Append a child's name to its creator's path; the root's path is `""`.
/// Source: `names.ts:37-41` `joinAgentPath`.
fn join_agent_path(parent_path : String?, name : String?) -> String? {
  match (parent_path, name) {
    (Some(parent), Some(name)) =>
      if parent == "" {
        Some(name)
      } else {
        Some(parent + "/" + name)
      }
    _ => None
  }
}

///|
/// Claim one sibling name against a creator's committed catalog and its
/// in-flight reservations.
/// Source: `names.ts:87-113` `SiblingNameReservations.reserve`. A requested
/// name must satisfy the grammar and be unused; an omission selects the first
/// free `agent-N`. The returned release returns the name to the pool and is
/// harmless when repeated.
fn reserve_sibling_name(
  pending : Map[String, Map[String, Bool]],
  creator : String,
  committed : Map[String, Bool],
  requested : String?,
) -> Result[(String, () -> Bool), SubagentError] {
  let held : Map[String, Bool] = match pending.get(creator) {
    Some(held) => held
    None => Map([])
  }
  let taken = fn(name : String) -> Bool {
    committed.get(name) == Some(true) || held.get(name) == Some(true)
  }
  let name = match requested {
    Some(requested) => {
      if !is_agent_name(requested) {
        return Err(
          InvalidAgentName(
            "agent name " +
            Json::string(requested).stringify() +
            " is invalid; use 1-32 lower-case letters, digits, or hyphens " +
            "starting with a letter, other than \"" +
            root_agent_name +
            "\"",
          ),
        )
      }
      if taken(requested) {
        return Err(
          DuplicateAgentName(
            "agent name " +
            Json::string(requested).stringify() +
            " is already used by another subagent you created; choose another name",
          ),
        )
      }
      requested
    }
    None => {
      let mut ordinal = 1
      while taken("agent-" + ordinal.to_string()) {
        ordinal = ordinal + 1
      }
      "agent-" + ordinal.to_string()
    }
  }
  held[name] = true
  Ok(
    (
      name,
      fn() -> Bool {
        let owned = match pending.get(creator) {
          Some(held) => held
          None => return false
        }
        if owned.get(name) != Some(true) {
          return false
        }
        let _ = owned.remove(name)
        // A creator with no remaining claims leaves no empty entry behind; a
        // later reservation re-creates it. The set is mutated in place, so a
        // stale release removes only its own name.
        if owned.is_empty() {
          let _ = pending.remove(creator)
        }
        true
      },
    ),
  )
}
