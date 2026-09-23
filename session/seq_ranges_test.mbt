// Blackbox tests for the sourceEventSeqs range codec.
// Behavior cases mirror `packages/core/session/tests/seq-ranges.spec.ts`.

///|
fn expanded(values : Array[@session.EncodedSeq]) -> Array[Int] {
  match @session.decode_seq_ranges(values) {
    Ok(decoded) => decoded
    Err(message) => {
      println("unexpected decode error: \{message}")
      panic()
    }
  }
}

///|
fn ranges(values : Array[Int]) -> Array[@session.EncodedSeq] {
  @session.encode_seq_ranges(values)
}

///|
test "round-trips representative and degenerate sequence lists" {
  let samples : Array[Array[Int]] = [
    [],
    [5],
    [10, 11, 12, 13, 14],
    [16, 17, 100, 200, 201, 202, 203],
    [3, 2],
    [2147483646, 0, 2147483645],
  ]
  for values in samples {
    assert_eq(expanded(ranges(values)), values)
  }
}

///|
test "encodes only profitable increasing runs" {
  assert_eq(ranges([1, 3, 4, 5, 7]), [
    @session.Single(1),
    @session.Range(3, 5),
    @session.Single(7),
  ])
  assert_eq(ranges([1, 3, 4, 7]), [
    @session.Single(1),
    @session.Single(3),
    @session.Single(4),
    @session.Single(7),
  ])
  // A non-increasing list is echoed as singles, unencoded but lossless.
  assert_eq(ranges([3, 2]), [@session.Single(3), @session.Single(2)])
}

///|
test "does not impose a persistence-only source-event length limit" {
  let values : Array[Int] = []
  for index in 0..<=1000000 {
    values.push(index)
  }
  assert_eq(ranges(values), [@session.Range(0, 1000000)])
}

///|
test "rejects impossible expansions" {
  // A range requires start <= end.
  assert_true(@session.decode_seq_ranges([@session.Range(4, 2)]) is Err(_))
  // A decoded stream containing a range must be strictly increasing.
  assert_true(
    @session.decode_seq_ranges([@session.Range(2, 5), @session.Range(4, 7)])
    is Err(_),
  )
  // The per-event entry budget applies to singles and ranges alike.
  assert_true(
    @session.decode_seq_ranges([@session.Single(0)], max_entries=0) is Err(_),
  )
  assert_true(
    @session.decode_seq_ranges([@session.Range(0, 10)], max_entries=10)
    is Err(_),
  )
  // Exactly at budget is allowed.
  let expected : Array[Int] = []
  for i in 0..<10 {
    expected.push(i)
  }
  assert_eq(
    @session.decode_seq_ranges([@session.Range(0, 9)], max_entries=10),
    Ok(expected),
  )
  // Negative single sequences are rejected.
  assert_true(@session.decode_seq_ranges([@session.Single(-1)]) is Err(_))
}

///|
test "decode returns sequences matching the encoded form" {
  assert_eq(
    expanded([@session.Single(1), @session.Range(3, 5), @session.Single(7)]),
    [1, 3, 4, 5, 7],
  )
  // No range present: the strict-increase check does not apply to raw singles.
  assert_eq(expanded([@session.Single(3), @session.Single(2)]), [3, 2])
}
