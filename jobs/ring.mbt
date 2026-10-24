// The bounded output ring behind one job.
//
// Ported from deepseek-harness `packages/jobs/jobs-local/src/ring.ts`
// (113 lines) verbatim in behavior: chunks at absolute byte offsets, head
// eviction that never moves an assigned offset, and non-consuming reads
// from any offset.
//
// # Deviations from the TS source
//
// **UTF-8 lengths are computed per code point, not through Buffer.** The
// port counts each `Char`'s UTF-8 size (1–4 bytes) and slices tails by code
// points bounded by the byte budget — the surviving text still never starts
// inside a code point, which is the invariant `utf8Tail` proved.

///|
/// One retained ring entry; `bytes` caches the chunk's UTF-8 length.
priv struct RingChunk {
  mut at : Int
  mut text : String
  mut bytes : Int
  channel : JobChannel?
  mut gap_before : Bool
}

///|
/// The UTF-8 byte length of one string.
pub fn utf8_byte_length(text : String) -> Int {
  let mut total = 0
  for ch in text {
    let cp = ch.to_int()
    total = total +
      (if cp < 0x80 {
        1
      } else if cp < 0x800 {
        2
      } else if cp < 0x10000 {
        3
      } else {
        4
      })
  }
  total
}

///|
/// The UTF-8-safe tail of `text` no longer than `max_bytes`: the byte cut
/// advances past continuation bytes so the surviving text never starts
/// inside a code point.
/// Source: `ring.ts:27-35` `utf8Tail`.
fn utf8_tail(text : String, max_bytes : Int) -> (String, Int) {
  let chars : Array[Char] = []
  for ch in text {
    chars.push(ch)
  }
  let kept : Array[Char] = []
  let mut kept_bytes = 0
  for index = chars.length() - 1; index >= 0; index = index - 1 {
    let cp = chars[index].to_int()
    let size = if cp < 0x80 {
      1
    } else if cp < 0x800 {
      2
    } else if cp < 0x10000 {
      3
    } else {
      4
    }
    if kept_bytes + size > max_bytes {
      break
    }
    kept_bytes = kept_bytes + size
    kept.push(chars[index])
  }
  let reversed : Array[Char] = []
  for index = kept.length() - 1; index >= 0; index = index - 1 {
    reversed.push(kept[index])
  }
  let mut tail = ""
  for ch in reversed {
    tail = tail + ch.to_string()
  }
  (tail, kept_bytes)
}

///|
/// The bounded output ring behind one job: chunks at absolute byte offsets,
/// head eviction that never moves an assigned offset, and non-consuming
/// reads from any offset.
/// Source: `ring.ts:38` `OutputRing`.
pub struct OutputRing {
  /// Retained chunks in offset order.
  priv chunks : Array[RingChunk]
  /// Sum of the retained chunks' byte lengths.
  pub mut retained_bytes : Int
  /// Total UTF-8 bytes ever appended — the offset the next chunk starts at.
  pub mut total : Int
  /// Offset of the oldest retained byte (equals `total` when nothing is
  /// retained).
  pub mut earliest : Int
}

///|
/// Create one empty ring.
pub fn OutputRing::new() -> OutputRing {
  { chunks: [], retained_bytes: 0, total: 0, earliest: 0, }
}

///|
/// Append one chunk and trim the head to `cap`. Returns `false` when the
/// chunk was empty and nothing changed.
/// Source: `ring.ts:55-69` `append`.
pub fn OutputRing::append(
  self : OutputRing,
  text : String,
  options : JobAppendOptions?,
  cap : Int,
) -> Bool {
  if text.length() == 0 {
    return false
  }
  let bytes = utf8_byte_length(text)
  self.chunks.push({
    at: self.total,
    text,
    bytes,
    channel: match options {
      Some(options) => options.channel
      None => None
    },
    gap_before: match options {
      Some(options) => options.gap_before
      None => false
    },
  })
  self.total = self.total + bytes
  self.retained_bytes = self.retained_bytes + bytes
  self.trim(cap)
  true
}

///|
/// Drop retained head chunks until the ring fits `cap`; a single oversized
/// chunk keeps only its UTF-8-safe tail with a gap marker.
/// Source: `ring.ts:76-93` `trim`.
pub fn OutputRing::trim(self : OutputRing, cap : Int) -> Unit {
  while self.retained_bytes > cap && self.chunks.length() > 1 {
    let dropped = self.chunks.remove(0)
    self.retained_bytes = self.retained_bytes - dropped.bytes
  }
  if self.chunks.length() == 1 && self.chunks[0].bytes > cap {
    let single = self.chunks[0]
    let _ = single
    let tail = utf8_tail(single.text, cap)
    single.at = single.at + (single.bytes - tail.1)
    single.text = tail.0
    single.bytes = tail.1
    single.gap_before = true
    self.retained_bytes = tail.1
  }
  self.earliest = if self.chunks.length() > 0 {
    self.chunks[0].at
  } else {
    self.total
  }
}

///|
/// Retained chunks overlapping `[from, total)` as fresh wire chunks.
/// Source: `ring.ts:100-112` `readFrom`.
pub fn OutputRing::read_from(self : OutputRing, from : Int) -> JobOutputRead {
  let chunks : Array[JobChunk] = []
  for chunk in self.chunks {
    if chunk.at + chunk.bytes <= from {
      continue
    }
    chunks.push({
      at: chunk.at,
      text: chunk.text,
      channel: chunk.channel,
      gap_before: chunk.gap_before,
    })
  }
  { chunks, next: self.total, lossy: from < self.earliest, }
}
