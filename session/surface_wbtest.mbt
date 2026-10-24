// Whitebox tests for the surface fold's internal helpers.
//
// These cover the invariants the port had to write out by hand where the TS
// source leaned on a JavaScript runtime facility: `Array.prototype.splice`
// (`splice_one`), object spread with an overwritten field
// (`tool_result_shape`), and `Set`/`Array` membership by object identity
// (`holds_projection`).

///|
/// A numbered sequence list, for the splice cases.
fn wb_seqs(values : Array[Int]) -> Array[SessionSeq] {
  values.map(seq_of)
}

///|
/// The raw values of a sequence list.
fn wb_values(values : Array[SessionSeq]) -> Array[Int] {
  values.map(fn(value) { value.value })
}

///|
/// One tool-result payload with an explicit identity, so two of them can be
/// compared as "the same result, different content".
fn wb_tool_data(
  id : String,
  call_id : String,
  value : String,
  is_error : Bool,
) -> ToolResultData {
  {
    turn: 1,
    step: 1,
    message: @llm.create_tool_result_message(id=@llm.message_id(id), input={
      call_id: @llm.tool_call_id(call_id),
      content: [@llm.Text({ text: value, })],
      is_error,
    }),
    error: None,
    meta: None,
  }
}

///|
/// The rejection text of one range lookup, panicking when it resolved.
fn wb_range_rejection(
  state : SurfaceFoldState,
  start : SessionSeq,
  end : SessionSeq,
) -> String {
  try {
    let _ = replacement_range(state, start, end)
    println("expected the range lookup to be rejected")
    panic()
  } catch {
    error => error.message()
  }
}

///|
test "splice_one replaces an inclusive range in place, keeping the array identity" {
  let nodes = wb_seqs([1, 2, 3, 4, 5])
  let live = nodes
  splice_one(nodes, 1, 2, seq_of(9))
  assert_true(physical_equal(nodes, live))
  assert_eq(wb_values(nodes), [1, 9, 4, 5])
  // A single-element range still splices exactly one slot.
  splice_one(nodes, 0, 0, seq_of(7))
  assert_eq(wb_values(nodes), [7, 9, 4, 5])
  // A range covering the whole array collapses it to one entry.
  splice_one(nodes, 0, 3, seq_of(0))
  assert_eq(wb_values(nodes), [0])
  assert_true(physical_equal(nodes, live))
}

///|
test "replacement_range reports the shadowed entries and locates a nested range" {
  let state = create_fold_state()
  state.nodes.push(seq_of(0))
  state.nodes.push(seq_of(1))
  state.nodes.push(seq_of(2))
  let whole = replacement_range(state, seq_of(0), seq_of(2))
  assert_eq(whole.start_idx, 0)
  assert_eq(whole.end_idx, 2)
  assert_eq(wb_values(whole.shadowed_seqs), [0, 1, 2])
  let nested = replacement_range(state, seq_of(1), seq_of(2))
  assert_eq(nested.start_idx, 1)
  assert_eq(wb_values(nested.shadowed_seqs), [1, 2])
  // The shadowed list follows SURFACE order, not numeric order: a prior
  // replacement can leave a lower seq behind a higher one.
  let reordered = create_fold_state()
  reordered.nodes.push(seq_of(2))
  reordered.nodes.push(seq_of(1))
  let reversed = replacement_range(reordered, seq_of(2), seq_of(1))
  assert_eq(reversed.start_idx, 0)
  assert_eq(reversed.end_idx, 1)
  assert_eq(wb_values(reversed.shadowed_seqs), [2, 1])
}

///|
test "replacement_range rejects a missing start, a missing end, and a reversed range" {
  let state = create_fold_state()
  state.nodes.push(seq_of(0))
  state.nodes.push(seq_of(1))
  assert_true(
    wb_range_rejection(state, seq_of(5), seq_of(0)).contains(
      "surface replace: start seq 5 not found in surface",
    ),
  )
  assert_true(
    wb_range_rejection(state, seq_of(0), seq_of(5)).contains(
      "surface replace: end seq 5 not found in surface",
    ),
  )
  assert_true(
    wb_range_rejection(state, seq_of(1), seq_of(0)).contains(
      "is after end seq 0",
    ),
  )
}

///|
test "tool_result_shape ignores only the model-facing content" {
  let before = wb_tool_data("m", "call", "before", false)
  let after = wb_tool_data("m", "call", "after", false)
  assert_eq(tool_result_shape(before), tool_result_shape(after))
  // A different call id is not a content-only change.
  assert_false(
    tool_result_shape(before) ==
    tool_result_shape(wb_tool_data("m", "other", "before", false)),
  )
  // Neither is a flipped failure flag...
  assert_false(
    tool_result_shape(before) ==
    tool_result_shape(wb_tool_data("m", "call", "before", true)),
  )
  // ...nor a different message identity.
  assert_false(
    tool_result_shape(before) ==
    tool_result_shape(wb_tool_data("other", "call", "before", false)),
  )
  // The read is idempotent: blanking an already-blanked first block is a no-op.
  assert_eq(
    tool_result_shape(tool_result_shape(before)),
    tool_result_shape(before),
  )
}

///|
test "holds_projection compares definitions by identity, not by event type" {
  let first_definition = WbProjection::{ label: "first", }
  let second_definition = WbProjection::{ label: "second", }
  assert_eq(first_definition.label, "first")
  // Coerce each definition to the trait reference exactly ONCE. On wasm-gc each
  // coercion of a struct value allocates a fresh trait object, so re-coercing
  // `first_definition` at the call site would compare two distinct boxes; the
  // default target reuses one object and would mask the difference.
  let first : &SessionMessageProjection = first_definition
  let second : &SessionMessageProjection = second_definition
  // Both report the SAME event type, so only identity can tell them apart.
  assert_eq(first.event_type(), "wb/project")
  assert_eq(first.event_type(), second.event_type())
  let list : Array[&SessionMessageProjection] = [first]
  // The same reference, reused: present.
  assert_true(holds_projection(list, first))
  // Reading it back out of the array preserves the reference too.
  assert_true(holds_projection(list, list[0]))
  // A different instance of the same type: absent.
  assert_false(holds_projection(list, second))
  // Nothing registered: absent.
  assert_false(holds_projection([], first))
}

///|
test "apply_surface_plan records the projection reference it is handed" {
  let definition : &SessionMessageProjection = WbProjection::{ label: "fold", }
  let state = create_fold_state()
  let _ = apply_surface_plan(state, Some(ProjectPlan(definition, Map([]))))
  assert_eq(state.projections.length(), 1)
  assert_true(physical_equal(state.projections[0], definition))
  // Folding the SAME reference again is a no-op: the identity set holds it.
  let _ = apply_surface_plan(state, Some(ProjectPlan(definition, Map([]))))
  assert_eq(state.projections.length(), 1)
  assert_true(physical_equal(state.projections[0], definition))
}

///|
/// A definition that reports one event type regardless of its label, so the
/// identity check cannot be satisfied by the type alone.
struct WbProjection {
  label : String
}

///|
impl SessionMessageProjection for WbProjection with fn event_type(_self) {
  "wb/project"
}

///|
impl SessionMessageProjection for WbProjection with fn project(
  _self,
  _event,
  _context,
) {
  Ok(Map([]))
}
