// Lossless range encoding for JSONL `sourceEventSeqs` arrays.
// Ported from deepseek-harness `packages/core/session/src/seq-ranges.ts`.
//
// Deviation from the TS source: `decodeSeqRanges` validates a parsed
// `unknown` JSON value, so its "must be an array" and "[start, end] pairs"
// arity checks are unreachable over the typed `EncodedSeq` enum; those
// structural checks belong to the JSON decoding layer. The value checks
// (non-negative, start <= end, strict increase, per-event entry budget)
// remain and return `Result` instead of throwing.

///|
/// A stored source sequence or inclusive consecutive range.
/// Source: `seq-ranges.ts` `EncodedSeq`.
pub(all) enum EncodedSeq {
  Single(Int)
  Range(Int, Int)
} derive(Eq, Debug)

///|
/// Whether the values are strictly increasing.
/// Source: `seq-ranges.ts` `isStrictlyIncreasing`.
fn strictly_increasing(values : Array[Int]) -> Bool {
  for index, value in values {
    if index > 0 && value <= values[index - 1] {
      return false
    }
  }
  true
}

///|
/// Replace profitable consecutive runs with inclusive pairs. A
/// non-strictly-increasing input is echoed as singles (unencodable input
/// keeps its storage form lossless). Source: `seq-ranges.ts`
/// `encodeSeqRanges`.
pub fn encode_seq_ranges(values : Array[Int]) -> Array[EncodedSeq] {
  if !strictly_increasing(values) {
    let singles : Array[EncodedSeq] = []
    for value in values {
      singles.push(Single(value))
    }
    return singles
  }
  let encoded : Array[EncodedSeq] = []
  let mut start = 0
  while start < values.length() {
    let mut end = start
    while end + 1 < values.length() && values[end + 1] == values[end] + 1 {
      end += 1
    }
    if end - start >= 2 {
      encoded.push(Range(values[start], values[end]))
    } else {
      for index in start..<=end {
        encoded.push(Single(values[index]))
      }
    }
    start = end + 1
  }
  encoded
}

///|
/// Expand a storage-form source sequence array into in-memory sequences,
/// enforcing the owning event's entry budget. Source: `seq-ranges.ts`
/// `decodeSeqRanges`.
pub fn decode_seq_ranges(
  value : Array[EncodedSeq],
  max_entries? : Int,
) -> Result[Array[Int], String] {
  let budget = match max_entries {
    Some(entries) => entries
    // The TS default is the 53-bit safe-integer maximum; MoonBit Int caps
    // at this width.
    None => 2147483647
  }
  let decoded : Array[Int] = []
  let mut has_range = false
  for entry in value {
    match entry {
      Single(seq) => {
        if seq < 0 {
          return Err("sourceEventSeqs must contain non-negative safe integers")
        }
        if decoded.length() >= budget {
          return Err("sourceEventSeqs exceeds its event sequence")
        }
        decoded.push(seq)
      }
      Range(start, end) => {
        if start < 0 || end < 0 {
          return Err("sourceEventSeqs must contain non-negative safe integers")
        }
        if end < start {
          return Err("sourceEventSeqs ranges require start <= end")
        }
        let length = end - start + 1
        if length > budget - decoded.length() {
          return Err("sourceEventSeqs range exceeds its event sequence")
        }
        for seq in start..<=end {
          decoded.push(seq)
        }
        has_range = true
      }
    }
  }
  if has_range && !strictly_increasing(decoded) {
    return Err("sourceEventSeqs ranges must be strictly increasing")
  }
  Ok(decoded)
}
