// Blackbox tests for the sourceEventSeqs range codec.
// Behavior cases mirror `packages/core/session/tests/seq-ranges.spec.ts`.
//
// The codec itself landed with the base-types branch; this stage verified it
// against `seq-ranges.ts` line by line and re-expressed the spec's rejection
// cases as message assertions, which the spec writes as regexes. Two of the
// spec's inputs — the bare string `'nope'` and the arity-wrong pair `[[1]]` —
// are shapes the typed `EncodedSeq` cannot hold, so their rejections
// (`must be an array`, `[start, end] pairs`) belong to the JSON decoding layer
// and are declared rather than asserted.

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
/// The rejection text of one decode, panicking when it accepted.
fn decode_rejection(
  values : Array[@session.EncodedSeq],
  max_entries? : Int,
) -> String {
  match @session.decode_seq_ranges(values, max_entries?) {
    Ok(_) => {
      println("expected the decode to reject")
      panic()
    }
    Err(message) => message
  }
}

///|
test "round-trips representative and degenerate sequence lists (seq-ranges.spec.ts:7)" {
  let samples : Array[Array[Int]] = [
    [],
    [5],
    [10, 11, 12, 13, 14],
    [16, 17, 100, 200, 201, 202, 203],
    [3, 2],
    // The spec's `MAX_SAFE_INTEGER - 1, 0, MAX_SAFE_INTEGER - 2`; MoonBit
    // `Int` is 32-bit, so the port uses its own analogue pair.
    [2147483646, 0, 2147483645],
  ]
  for values in samples {
    assert_eq(expanded(ranges(values)), values)
  }
}

///|
test "encodes only profitable increasing runs (seq-ranges.spec.ts:18)" {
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
  // A non-increasing list is echoed as singles: unencoded, but lossless.
  assert_eq(ranges([3, 2]), [@session.Single(3), @session.Single(2)])
}

///|
test "does not impose a persistence-only source-event length limit (seq-ranges.spec.ts:24)" {
  let values : Array[Int] = []
  for index in 0..<=1000000 {
    values.push(index)
  }
  assert_eq(ranges(values), [@session.Range(0, 1000000)])
}

///|
test "rejects malformed or impossible expansions (seq-ranges.spec.ts:29)" {
  // A range requires start <= end.
  assert_true(
    decode_rejection([@session.Range(4, 2)]).contains(
      "ranges require start <= end",
    ),
  )
  // A decoded stream containing a range must be strictly increasing.
  assert_true(
    decode_rejection([@session.Range(2, 5), @session.Range(4, 7)]).contains(
      "ranges must be strictly increasing",
    ),
  )
  // The per-event entry budget applies to singles and ranges alike.
  assert_true(
    decode_rejection([@session.Single(0)], max_entries=0).contains(
      "exceeds its event sequence",
    ),
  )
  assert_true(
    decode_rejection([@session.Range(0, 10)], max_entries=10).contains(
      "exceeds its event sequence",
    ),
  )
  // Negative single sequences are rejected.
  assert_true(
    decode_rejection([@session.Single(-1)]).contains(
      "non-negative safe integers",
    ),
  )
  // A negative range endpoint is rejected the same way.
  assert_true(
    decode_rejection([@session.Range(-1, 3)]).contains(
      "non-negative safe integers",
    ),
  )
}

///|
test "admits a decode exactly at the entry budget (seq-ranges.spec.ts:36)" {
  let expected : Array[Int] = []
  for index in 0..<10 {
    expected.push(index)
  }
  assert_eq(
    @session.decode_seq_ranges([@session.Range(0, 9)], max_entries=10),
    Ok(expected),
  )
  assert_eq(
    @session.decode_seq_ranges([@session.Single(0)], max_entries=1),
    Ok([0]),
  )
}

///|
test "decode returns sequences matching the encoded form (seq-ranges.spec.ts:18)" {
  assert_eq(
    expanded([@session.Single(1), @session.Range(3, 5), @session.Single(7)]),
    [1, 3, 4, 5, 7],
  )
  // No range present: the strict-increase check does not apply to raw singles.
  assert_eq(expanded([@session.Single(3), @session.Single(2)]), [3, 2])
  assert_eq(expanded([]), [])
}
