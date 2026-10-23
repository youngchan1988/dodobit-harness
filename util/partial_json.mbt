// Lazily scanned view of one JSON object's top-level fields, built from text
// that may still be streaming or from an already parsed object. Nothing is
// scanned until a reader asks; the view remembers every question it answered
// and reports changed answers when the owner refreshes for publication. Used
// for model tool-call arguments: a row reads the fields it cares about at
// whatever granularity it displays, at every stage of the call.
//
// Ported from deepseek-harness `packages/util/values/src/partial-json.ts` (666 lines).
//
// Deviations from the TS source, all deliberate:
// - `JsonValue` is the built-in `Json`, per the package-wide decision recorded
//   in `values.mbt`; parsed values and `from_object` payloads are `Json`.
// - MoonBit `String` is UTF-16 and, like a JavaScript string, can physically
//   hold a lone surrogate code unit, so the incremental escape decoder mirrors
//   `String.fromCharCode` per `\uXXXX` escape exactly (including unpaired
//   halves) and `String::length` is already the decoded UTF-16 length the TS
//   readers report.
// - The closed-string fast path in `textNow` (`partial-json.ts:342`) parsed the
//   raw content with `JSON.parse` and fell back to the incremental reader when
//   that rejected the text. The port always uses the incremental reader: it
//   produces the same decoded text, and core's `@json.parse` would reject the
//   lone-surrogate escapes the incremental reader must accept.
// - `valueNow` still parses a closed non-string range with the JSON parser, but
//   with core's `@json.parse` instead of `JSON.parse`. Core's parser rejects a
//   document whose only defect is an unpaired surrogate escape (inside a nested
//   string or key of the value); JavaScript accepts it. Such a value reports
//   `invalid` in the port where JS would parse it. `tests/partial-json.spec.ts`
//   never exercises that corner.
// - Escaped *keys* are decoded by a small local decoder (`decode_escaped_key`)
//   instead of `JSON.parse`, with the same accept/reject behavior.
// - TS getters (`isSealed`, `invalid`) become methods. `append`'s thrown
//   `Error` becomes the raising method + `AppendToSealedView` suberror, the
//   port's idiom for catchable refusals.
// - `PartialArguments.EMPTY` becomes `PartialArguments::empty()`; MoonBit has
//   no static class fields. The settlement split `append`/`retain` exists so
//   the constructors can append without raising.
// - The `#reads` map's `${kind}/${key}` string identity is kept verbatim
//   (`observe`'s `id`), including its key-collision behavior.
// - `Object.hasOwn` / `Object.keys` over the parsed-object source become
//   `Map::contains` / `Map::keys`; insertion order matches `Object.keys`.
// - `PartialArguments` implements `Eq` structurally over exactly the TS class's
//   enumerable fields — `chunks`, `object`, `sealed` (`partial-json.ts:108-115`)
//   — so two views over the same source compare equal however far each has
///  been read, and scan caches or remembered reads never participate.
/// - Number options (`step`, `offset`, `maxLength`) are `Int`, so the TS
///   `Math.floor` normalizations become integer guards.
/// - `sealed` is a reserved word in MoonBit, so the field is `sealed_`.
/// - `slice` and the `readString` copy paths assemble their result code unit
///   by code unit (`take_units_from`): a `limit`-bounded read may stop between
///   the units of a surrogate pair, which JavaScript slices allow and a
///   `StringView` slice rejects. MoonBit `String` holds lone surrogates just
///   like a JavaScript string, so decoded text, lengths, and prefixes are
///   identical to the TS answers (see `partial_json_test.mbt`).

///|
/// Granularity of a length read; a change is reported only when the rounded-up
/// step moves.
/// Source: `partial-json.ts:16` `LengthReadOptions`.
pub(all) struct LengthReadOptions {
  /// Characters per step; `None` means 1 (every character counts).
  step : Int?
  /// Completed characters included in the displayed total; affects change
  /// detection only.
  offset : Int?
}

///|
/// Scanner position inside the object text.
/// Source: `partial-json.ts:26` `Mode`.
priv enum Mode {
  Root
  KeyOrEnd
  KeyOnly
  Key
  Colon
  Value
  Str
  Scalar
  Nested
  CommaOrEnd
  Closed
  Invalid
}

///|
/// A content reader advances independently of the boundary scanner.
/// Source: `partial-json.ts:34` `StringRead`.
priv struct StringRead {
  mut at : Int
  mut length : Int
  mut text : String
}

///|
/// Raw ranges exclude string quotes; a non-string range includes the value's
/// own brackets. Source: `partial-json.ts:42-50` `Entry`, split into two
/// structs behind the closed enum the port uses in place of the TS union.
priv struct StrEntry {
  start : Int
  mut end : Int
  mut needs_decoding : Bool
  mut invalid_at : Int?
  mut length : StringRead?
  mut text : StringRead?
  mut prefixes : Map[Int, StringRead]?
}

///|
/// Source: `partial-json.ts:50` — the `{ kind: 'value', ... }` arm of `Entry`.
priv struct ValEntry {
  start : Int
  mut end : Int
  mut parsed : Json?
  mut invalid : Bool
}

///|
/// One located field: decoded lazily, cached per reader kind.
priv enum Entry {
  EString(StrEntry)
  EValue(ValEntry)
}

///|
/// One answered question, kept to detect whether later text changes the
/// answer. `answer` closes over the view, mirroring the TS closure.
/// Source: `partial-json.ts:55-59` `Read`.
priv struct Read {
  completion : Bool
  answer : () -> ReadAnswer
  mut last : ReadAnswer
}

///|
/// The compared shape of a remembered answer. TS stores `unknown` and compares
/// with `Object.is`; the closed enum collapses that to the five shapes the
/// readers actually produce. `Text` compares by content (TS string identity is
/// content equality for primitives), `Length` by the rounded value, `Count` is
/// the `keys` read's length projection, and `ValuePresent` is a `value` read's
/// definedness — a value answer can transition undefined → parsed but never
/// back, and a parsed value is cached in its entry, so definedness is exactly
/// what `Object.is` sees.
priv enum ReadAnswer {
  Bool(Bool)
  Count(Int)
  Text(String?)
  Length(Int?)
  ValuePresent(Bool)
} derive(Eq)

///|
/// `Number.POSITIVE_INFINITY` as an `Int` bound for uncapped reads.
let infinity : Int = 2147483647

///|
/// The view. A streaming instance grows through `append`; `from_text` and
/// `from_object` build sealed instances over a finished call. Every reader is
/// total: an absent or differently typed field answers `None` (or `false`),
/// never throws.
/// Source: `partial-json.ts:85` `PartialArguments`.
pub struct PartialArguments {
  priv chunks : Array[String]
  priv mut object : Map[String, Json]?
  priv mut sealed_ : Bool
  // Scan progress, located fields, and remembered reads are caches over the
  // source (`partial-json.ts:108-121`).
  priv ends : Array[Int]
  priv mut size : Int
  priv mut consumed : Int
  priv mut mode : Mode
  priv mut escape : Bool
  priv mut key_start : Int
  priv mut key_escaped : Bool
  priv mut key : String
  priv mut current : Entry?
  priv nested_ends : Array[Char]
  priv mut nested_in_string : Bool
  priv mut invalid_at : Int?
  priv mut invalid_value : Bool
  priv entries : Map[String, Entry]
  priv order : Array[String]
  priv reads : Map[String, Read]
}

///|
/// The view of a call with no arguments available.
/// Source: `partial-json.ts:89` `PartialArguments.EMPTY`
/// (`PartialArguments.fromObject({})`).
pub fn PartialArguments::empty() -> PartialArguments {
  PartialArguments::from_object(Json::empty_object())
}

///|
/// A streaming view with no text yet. Source: `partial-json.ts:85`
/// `constructor` — the implicit initial field values.
pub fn PartialArguments::new() -> PartialArguments {
  {
    chunks: [],
    object: None,
    sealed_: false,
    ends: [],
    size: 0,
    consumed: 0,
    mode: Root,
    escape: false,
    key_start: 0,
    key_escaped: false,
    key: "",
    current: None,
    nested_ends: [],
    nested_in_string: false,
    invalid_at: None,
    invalid_value: false,
    entries: Map([]),
    order: [],
    reads: Map([]),
  }
}

///|
/// View finished argument text without scanning it until a reader asks.
/// Source: `partial-json.ts:96` `PartialArguments.fromText`.
pub fn PartialArguments::from_text(text : String) -> PartialArguments {
  let view = PartialArguments::new()
  view.retain(text)
  view.sealed_ = true
  view
}

///|
/// View an already parsed argument payload, such as a PTC dispatch object. A
/// non-object payload has no fields. Source: `partial-json.ts:106`
/// `PartialArguments.fromObject`.
pub fn PartialArguments::from_object(value : Json) -> PartialArguments {
  let view = PartialArguments::new()
  view.object = match value {
    Object(entries) => Some(entries)
    _ => Some(Map([]))
  }
  view.sealed_ = true
  view
}

///|
/// Refusal of `append` on a sealed view.
/// Source: `partial-json.ts:191` — `throw new Error('PartialArguments: cannot
/// append to a sealed view')`.
pub suberror AppendToSealedView {
  AppendToSealedView
}

///|
/// The refusal message, matching the TS `Error` message.
pub fn AppendToSealedView::message(_self : AppendToSealedView) -> String {
  "PartialArguments: cannot append to a sealed view"
}

///|
/// Whether this view rejects further appends; does not scan text or register
/// reads. Source: `partial-json.ts:139` `get isSealed`.
pub fn PartialArguments::is_sealed(self : PartialArguments) -> Bool {
  self.sealed_
}

///|
/// Whether indexing or a content read found invalid JSON; unread value contents
/// are not validated. Source: `partial-json.ts:144` `get invalid`.
pub fn PartialArguments::invalid(self : PartialArguments) -> Bool {
  self.scan()
  self.mode is Invalid || self.invalid_value
}

///|
/// Retain streamed argument text without scanning or comparing observed
/// answers. Source: `partial-json.ts:187` `append`.
pub fn PartialArguments::append(
  self : PartialArguments,
  fragment : String,
) -> Unit raise AppendToSealedView {
  if self.sealed_ {
    raise AppendToSealedView
  }
  self.retain(fragment)
}

///|
/// The unguarded half of `append`, used by the constructors on a fresh view.
/// Source: `partial-json.ts:187-192` `append` past the seal check.
fn PartialArguments::retain(self : PartialArguments, fragment : String) -> Unit {
  if fragment.length() == 0 {
    return
  }
  self.chunks.push(fragment)
  self.size += fragment.length()
  self.ends.push(self.size)
}

///|
/// Reconcile a streamed prefix with authoritative complete text without
/// joining the fragments. Returns this view sealed with its caches retained
/// when every character matches; otherwise a new sealed view.
/// Source: `partial-json.ts:200` `settle`.
pub fn PartialArguments::settle(
  self : PartialArguments,
  text : String,
) -> PartialArguments {
  if self.object is Some(_) || text.length() != self.size {
    return PartialArguments::from_text(text)
  }
  let mut offset = 0
  for chunk in self.chunks {
    if take_units_from(
        at => text.unsafe_get(at),
        offset,
        offset + chunk.length(),
      ) !=
      chunk {
      return PartialArguments::from_text(text)
    }
    offset += chunk.length()
  }
  self.chunks.clear()
  self.ends.clear()
  if text.length() > 0 {
    self.chunks.push(text)
    self.ends.push(text.length())
  }
  self.sealed_ = true
  self
}

///|
/// Compare observed answers and advance their publication baseline. Unread
/// views remain unscanned. Content reads run before completion reads so a
/// decoding error cannot suppress a completion update.
/// Source: `partial-json.ts:220` `refresh`.
pub fn PartialArguments::refresh(self : PartialArguments) -> Bool {
  if self.reads.is_empty() {
    return false
  }
  self.scan()
  let mut changed = false
  let mut completions = false
  self.reads.each(fn(_id, read) {
    if read.completion {
      completions = true
    } else {
      changed = refresh_read(read) || changed
    }
  })
  if completions {
    self.reads.each(fn(_id, read) {
      if read.completion {
        changed = refresh_read(read) || changed
      }
    })
  }
  if self.sealed_ {
    self.reads.clear()
  }
  changed
}

///|
/// Recompute one remembered answer and report whether it moved.
/// Source: `partial-json.ts:250` `refreshRead`.
fn refresh_read(read : Read) -> Bool {
  let now = (read.answer)()
  if now == read.last {
    return false
  }
  read.last = now
  true
}

///|
/// Check whether no further fields can arrive: the outer object closed,
/// indexing failed, or the view is sealed. Unread values are not validated.
/// Source: `partial-json.ts:261` `closed`.
pub fn PartialArguments::closed(self : PartialArguments) -> Bool {
  self.scan()
  let result = self.closed_now()
  self.observe("closed/", false, fn() { Bool(self.closed_now()) }, Bool(result))
  result
}

///|
/// List discovered fields in first-appearance order.
/// Source: `partial-json.ts:270` `keys`.
pub fn PartialArguments::keys(self : PartialArguments) -> Array[String] {
  self.scan()
  let result = self.keys_now()
  self.observe(
    "keys/",
    false,
    fn() { Count(self.keys_now().length()) },
    Count(result.length()),
  )
  result
}

///|
/// Check whether a top-level field has appeared (a string opened or another
/// value began). Source: `partial-json.ts:279` `has`.
pub fn PartialArguments::has(self : PartialArguments, key : String) -> Bool {
  self.scan()
  let result = self.has_now(key)
  self.observe(
    "has/" + key,
    false,
    fn() { Bool(self.has_now(key)) },
    Bool(result),
  )
  result
}

///|
/// Check whether a field's closing delimiter has arrived, without validating
/// its contents. Source: `partial-json.ts:288` `complete`.
pub fn PartialArguments::complete(
  self : PartialArguments,
  key : String,
) -> Bool {
  self.scan()
  let result = self.complete_now(key)
  self.observe(
    "complete/" + key,
    true,
    fn() { Bool(self.complete_now(key)) },
    Bool(result),
  )
  result
}

///|
/// Read string length without materializing its text. The raw length is
/// returned; change detection compares `ceil((length + offset) / step)`.
/// Source: `partial-json.ts:298` `stringLength`.
pub fn PartialArguments::string_length(
  self : PartialArguments,
  key : String,
  options? : LengthReadOptions,
) -> Int? {
  let (step, offset) = match options {
    None => (1, 0)
    Some(opts) => {
      let step = match opts.step {
        None => 1
        Some(value) => if value < 1 { 1 } else { value }
      }
      let offset = match opts.offset {
        None => 0
        Some(value) => value
      }
      (step, offset)
    }
  }
  self.scan()
  let result = self.length_now(key, infinity)
  self.observe(
    "length:\{step}:\{offset}/" + key,
    false,
    fn() {
      match self.length_now(key, infinity) {
        None => Length(None)
        Some(length) => Length(Some(ceil_div(length + offset, step)))
      }
    },
    match result {
      None => Length(None)
      Some(length) => Length(Some(ceil_div(length + offset, step)))
    },
  )
  result
}

///|
/// Check a string against a decoded UTF-16 length limit without materializing
/// it. Source: `partial-json.ts:310` `stringExceeds`.
pub fn PartialArguments::string_exceeds(
  self : PartialArguments,
  key : String,
  max_length : Int,
) -> Bool {
  let limit = if max_length < 0 { 0 } else { max_length }
  self.scan()
  let length = match self.length_now(key, limit + 1) {
    None => 0
    Some(value) => value
  }
  let result = length > limit
  self.observe(
    "exceeds:\{limit}/" + key,
    false,
    fn() {
      let now = match self.length_now(key, limit + 1) {
        None => 0
        Some(value) => value
      }
      Bool(now > limit)
    },
    Bool(result),
  )
  result
}

///|
/// Read a decoded string, including a streaming prefix.
/// Source: `partial-json.ts:322` `text`.
pub fn PartialArguments::text(self : PartialArguments, key : String) -> String? {
  self.scan()
  let result = self.text_now(key)
  self.observe(
    "text/" + key,
    false,
    fn() { Text(self.text_now(key)) },
    Text(result),
  )
  result
}

///|
/// Read at most the first `max_length` decoded UTF-16 units of a string.
/// Source: `partial-json.ts:332` `textPrefix`.
pub fn PartialArguments::text_prefix(
  self : PartialArguments,
  key : String,
  max_length : Int,
) -> String? {
  let limit = if max_length < 1 { 1 } else { max_length }
  self.scan()
  let result = self.text_prefix_now(key, limit)
  self.observe(
    "prefix:\{limit}/" + key,
    false,
    fn() { Text(self.text_prefix_now(key, limit)) },
    Text(result),
  )
  result
}

///|
/// Read a completed non-string argument. Source: `partial-json.ts:343`
/// `value`.
pub fn PartialArguments::value(self : PartialArguments, key : String) -> Json? {
  self.scan()
  let result = self.value_now(key)
  self.observe(
    "value/" + key,
    false,
    fn() { ValuePresent(self.value_now(key) is Some(_)) },
    ValuePresent(result is Some(_)),
  )
  result
}

///|
/// Register one answered question on a streaming view; sealed views never
/// remember. `id` is the TS `${kind}/${key}` identity.
/// Source: `partial-json.ts:354-368` `remember`.
fn PartialArguments::observe(
  self : PartialArguments,
  id : String,
  completion : Bool,
  answer : () -> ReadAnswer,
  last : ReadAnswer,
) -> Unit {
  if !self.sealed_ && !self.reads.contains(id) {
    self.reads[id] = Read::{ completion, answer, last, }
  }
}

///|
/// Source: `partial-json.ts:371` `closedNow`.
fn PartialArguments::closed_now(self : PartialArguments) -> Bool {
  self.sealed_ || self.mode is Closed || self.mode is Invalid
}

///|
/// Source: `partial-json.ts:375` `keysNow`.
fn PartialArguments::keys_now(self : PartialArguments) -> Array[String] {
  match self.object {
    Some(entries) => entries.keys().collect()
    None => self.order.copy()
  }
}

///|
/// Source: `partial-json.ts:379` `hasNow`.
fn PartialArguments::has_now(self : PartialArguments, key : String) -> Bool {
  match self.object {
    Some(entries) => entries.contains(key)
    None => self.entries.contains(key)
  }
}

///|
/// Source: `partial-json.ts:383` `completeNow`.
fn PartialArguments::complete_now(
  self : PartialArguments,
  key : String,
) -> Bool {
  match self.object {
    Some(entries) => entries.contains(key)
    None =>
      match self.entries.get(key) {
        Some(EString(entry)) => entry.end >= 0 && entry.invalid_at is None
        Some(EValue(entry)) => entry.end >= 0 && !entry.invalid
        None => false
      }
  }
}

///|
/// Source: `partial-json.ts:391` `lengthNow`.
fn PartialArguments::length_now(
  self : PartialArguments,
  key : String,
  limit : Int,
) -> Int? {
  match self.object {
    Some(entries) =>
      match entries.get(key) {
        Some(Json::String(text)) => return Some(text.length())
        _ => return None
      }
    None => ()
  }
  match self.entries.get(key) {
    Some(EString(entry)) => {
      match entry.text {
        Some(read) if read.at == entry.end => return Some(read.length)
        _ => ()
      }
      let read = match entry.length {
        Some(read) => read
        None => {
          let read : StringRead = { at: entry.start, length: 0, text: "", }
          entry.length = Some(read)
          read
        }
      }
      self.read_string(entry, read, limit, false)
      Some(read.length)
    }
    _ => None
  }
}

///|
/// Source: `partial-json.ts:404` `textNow`, without the `JSON.parse` fast path
/// (see the file header).
fn PartialArguments::text_now(self : PartialArguments, key : String) -> String? {
  match self.object {
    Some(entries) =>
      match entries.get(key) {
        Some(Json::String(text)) => return Some(text)
        _ => return None
      }
    None => ()
  }
  match self.entries.get(key) {
    Some(EString(entry)) => {
      let read = match entry.text {
        Some(read) => read
        None => {
          let read : StringRead = { at: entry.start, length: 0, text: "", }
          entry.text = Some(read)
          read
        }
      }
      self.read_string(entry, read, infinity, true)
      Some(read.text)
    }
    _ => None
  }
}

///|
/// Source: `partial-json.ts:428` `textPrefixNow`.
fn PartialArguments::text_prefix_now(
  self : PartialArguments,
  key : String,
  max_length : Int,
) -> String? {
  match self.object {
    Some(entries) =>
      match entries.get(key) {
        Some(Json::String(text)) => {
          let capped = if text.length() < max_length {
            text.length()
          } else {
            max_length
          }
          return Some(take_units_from(at => text.unsafe_get(at), 0, capped))
        }
        _ => return None
      }
    None => ()
  }
  match self.entries.get(key) {
    Some(EString(entry)) => {
      let prefixes = match entry.prefixes {
        Some(prefixes) => prefixes
        None => {
          let prefixes : Map[Int, StringRead] = Map([])
          entry.prefixes = Some(prefixes)
          prefixes
        }
      }
      let read = match prefixes.get(max_length) {
        Some(read) => read
        None => {
          let read : StringRead = { at: entry.start, length: 0, text: "", }
          prefixes[max_length] = read
          read
        }
      }
      self.read_string(entry, read, max_length, true)
      Some(read.text)
    }
    _ => None
  }
}

///|
/// Source: `partial-json.ts:445` `valueNow`.
fn PartialArguments::value_now(self : PartialArguments, key : String) -> Json? {
  match self.object {
    Some(entries) =>
      match entries.get(key) {
        Some(Json::String(_)) | None => return None
        Some(field) => return Some(field)
      }
    None => ()
  }
  match self.entries.get(key) {
    Some(EValue(entry)) => {
      if entry.end < 0 || entry.invalid {
        return None
      }
      if entry.parsed is None {
        match parse_json_opt(self.slice(entry.start, entry.end)) {
          Some(parsed) => entry.parsed = Some(parsed)
          None => {
            entry.invalid = true
            self.invalid_value = true
          }
        }
      }
      if entry.invalid {
        None
      } else {
        entry.parsed
      }
    }
    _ => None
  }
}

///|
/// The chunk holding global offset `at`.
/// Source: `partial-json.ts:460` `chunkAt`.
fn PartialArguments::chunk_at(self : PartialArguments, at : Int) -> Int {
  let mut low = 0
  let mut high = self.ends.length()
  while low < high {
    let mid = (low + high) / 2
    if self.ends.unsafe_get(mid) <= at {
      low = mid + 1
    } else {
      high = mid
    }
  }
  low
}

///|
/// Materialize only a requested range, never the cumulative source. The range
/// is assembled code unit by code unit: a `limit`-bounded prefix may legally
/// split a surrogate pair (JavaScript slices happily land there), and a
/// `StringView` slice would reject the boundary.
/// Source: `partial-json.ts:474` `slice`.
fn PartialArguments::slice(
  self : PartialArguments,
  start : Int,
  end : Int,
) -> String {
  take_units_from(fn(at) { self.unit_at(at) }, start, end)
}

///|
/// The UTF-16 code unit at global offset `at`.
/// Source: `partial-json.ts:460` `chunkAt` + the chunk/base arithmetic in
/// `partial-json.ts:516-519`.
fn PartialArguments::unit_at(self : PartialArguments, at : Int) -> UInt16 {
  let index = self.chunk_at(at)
  let base = if index == 0 { 0 } else { self.ends.unsafe_get(index - 1) }
  self.chunks.unsafe_get(index).unsafe_get(at - base)
}

///|
/// Advance one string reader, decoding escapes one code unit at a time.
/// Source: `partial-json.ts:491` `readString`. The TS code walks one chunk at
/// a time; the port walks global code-unit positions instead, which is the
/// same sequence with the chunk bookkeeping folded into `unit_at` — and it
/// keeps raw copies correct when a bounded read stops between the units of a
/// surrogate pair.
fn PartialArguments::read_string(
  self : PartialArguments,
  entry : StrEntry,
  read : StringRead,
  limit : Int,
  materialize : Bool,
) -> Unit {
  let mut end = if entry.end < 0 { self.consumed } else { entry.end }
  if entry.invalid_at is Some(at) && at < end {
    end = at
  }
  if self.invalid_at is Some(at) && at < end {
    end = at
  }
  if !entry.needs_decoding {
    let length = minimum(end - read.at, limit - read.length)
    if length <= 0 {
      return
    }
    if materialize {
      read.text = read.text + self.slice(read.at, read.at + length)
    }
    read.at += length
    read.length += length
    return
  }
  while read.at < end && read.length < limit {
    // `partial-json.ts:516` `remaining.search(CONTENT_ESCAPE)`: the next
    // backslash or control character at/after `read.at`, capped at `end`.
    let mut boundary = end
    let mut probe = read.at
    while probe < end {
      let c = self.unit_at(probe).unsafe_to_char()
      if c == '\\' || c.to_int() < 0x20 {
        boundary = probe
        break
      }
      probe += 1
    }
    let length = minimum(boundary - read.at, limit - read.length)
    if length > 0 {
      if materialize {
        read.text = read.text + self.slice(read.at, read.at + length)
      }
      read.at += length
      read.length += length
      continue
    }
    // An escape or control character sits at `read.at`.
    let first = self.unit_at(read.at).unsafe_to_char()
    let type_ : Char? = if read.at + 1 < end {
      Some(self.unit_at(read.at + 1).unsafe_to_char())
    } else {
      None
    }
    let mut decoded : Char? = None
    let mut width = 2
    match (first, type_) {
      ('\\', None) if entry.end < 0 => return
      ('\\', Some('u')) => {
        let hex = self.slice(read.at + 2, minimum(end, read.at + 6))
        let mut valid = true
        let mut value = 0
        for i in 0..<hex.length() {
          let digit = hex_value(hex.unsafe_get(i).unsafe_to_char())
          if digit < 0 {
            valid = false
          } else {
            value = value * 16 + digit
          }
        }
        if valid {
          if hex.length() < 4 && entry.end < 0 {
            return
          }
          if hex.length() == 4 {
            decoded = Some(value.unsafe_to_char())
          }
        }
        width = 6
      }
      ('\\', Some(escape)) => decoded = simple_escape(escape)
      _ => ()
    }
    match decoded {
      None => {
        entry.invalid_at = Some(read.at)
        self.invalid_value = true
        return
      }
      Some(char) => {
        if materialize {
          read.text = read.text + String::from_array([char])
        }
        read.length += 1
        read.at += width
      }
    }
  }
}

///|
/// Locate new field ranges without decoding or parsing their contents.
/// Source: `partial-json.ts:551` `scan`.
fn PartialArguments::scan(self : PartialArguments) -> Unit {
  if self.object is Some(_) || self.consumed == self.size {
    return
  }
  let mut i = self.chunk_at(self.consumed)
  while i < self.chunks.length() && self.invalid_at is None {
    let pending = self.chunks.unsafe_get(i)
    let base = if i == 0 { 0 } else { self.ends.unsafe_get(i - 1) }
    let mut index = self.consumed - base
    while index < pending.length() {
      if self.mode is Invalid {
        break
      }
      if self.mode is Str || (self.mode is Nested && self.nested_in_string) {
        let end = self.string_boundary(pending, index)
        self.consumed += end - index
        index = end
        if index == pending.length() {
          break
        }
      }
      let c = pending.unsafe_get(index).unsafe_to_char()
      self.step(c, self.consumed)
      self.consumed += 1
      index += 1
    }
    i += 1
  }
}

///|
/// Find the end of the string content in `fragment` starting at `start`:
/// only raw quotes preceded by even backslash runs terminate a string. Returns
/// the fragment index of the terminating quote, or the fragment length when
/// the string continues in a later chunk.
/// Source: `partial-json.ts:573` `stringBoundary`.
fn PartialArguments::string_boundary(
  self : PartialArguments,
  fragment : String,
  start : Int,
) -> Int {
  let mut at = start
  let mut result = fragment.length()
  let mut terminated = false
  while !terminated {
    let quote = index_of_char_from(fragment, '"', at)
    let end = if quote < 0 { fragment.length() } else { quote }
    if self.mode is Str {
      match self.current {
        Some(EString(entry)) =>
          if !entry.needs_decoding && has_content_escape(fragment, at, end) {
            entry.needs_decoding = true
          }
        _ => ()
      }
    }
    let mut slash_start = end
    while slash_start > at &&
          fragment.unsafe_get(slash_start - 1).unsafe_to_char() == '\\' {
      slash_start -= 1
    }
    let escaped = ((end - slash_start) % 2 == 1) !=
      (slash_start == at && self.escape)
    self.escape = quote < 0 && escaped
    if quote < 0 || !escaped {
      result = end
      terminated = true
    } else {
      at = quote + 1
    }
  }
  result
}

///|
/// Source: `partial-json.ts:605` `step`.
fn PartialArguments::step(self : PartialArguments, c : Char, at : Int) -> Unit {
  match self.mode {
    Root => {
      if is_whitespace(c) {
        return
      }
      if c == '{' {
        self.mode = KeyOrEnd
        return
      }
      self.fail()
    }
    KeyOrEnd => {
      if is_whitespace(c) {
        return
      }
      if c == '}' {
        self.mode = Closed
        return
      }
      if c == '"' {
        self.begin_key(at)
        return
      }
      self.fail()
    }
    KeyOnly => {
      if is_whitespace(c) {
        return
      }
      if c == '"' {
        self.begin_key(at)
        return
      }
      self.fail()
    }
    Key => self.step_key(c, at)
    Colon => {
      if is_whitespace(c) {
        return
      }
      if c == ':' {
        self.mode = Value
        return
      }
      self.fail()
    }
    Value => self.begin_value(c, at)
    Str => {
      match self.current {
        Some(EString(entry)) => entry.end = at
        _ => abort("unreachable: Str mode holds a string entry")
      }
      self.current = None
      self.mode = CommaOrEnd
    }
    Scalar => self.step_scalar(c, at)
    Nested => self.step_nested(c, at)
    CommaOrEnd => {
      if is_whitespace(c) {
        return
      }
      if c == ',' {
        self.mode = KeyOnly
        return
      }
      if c == '}' {
        self.mode = Closed
        return
      }
      self.fail()
    }
    Closed => if is_whitespace(c) { () } else { self.fail() }
    Invalid => ()
  }
}

///|
/// Source: `partial-json.ts:672` `fail`.
fn PartialArguments::fail(self : PartialArguments) -> Unit {
  self.invalid_at = Some(self.consumed)
  self.mode = Invalid
  self.current = None
}

///|
/// Source: `partial-json.ts:679` `beginKey`.
fn PartialArguments::begin_key(self : PartialArguments, at : Int) -> Unit {
  self.mode = Key
  self.key_start = at + 1
  self.key_escaped = false
  self.escape = false
}

///|
/// Source: `partial-json.ts:687` `stepKey`.
fn PartialArguments::step_key(
  self : PartialArguments,
  c : Char,
  at : Int,
) -> Unit {
  if c.to_int() < 0x20 {
    self.fail()
    return
  }
  if self.escape {
    self.escape = false
    return
  }
  if c == '\\' {
    self.escape = true
    self.key_escaped = true
    return
  }
  if c != '"' {
    return
  }
  let raw = self.slice(self.key_start, at)
  if self.key_escaped {
    match decode_escaped_key(raw) {
      Some(key) => {
        self.key = key
        self.mode = Colon
      }
      None => self.fail()
    }
  } else {
    self.key = raw
    self.mode = Colon
  }
}

///|
/// Source: `partial-json.ts:714` `open`.
fn PartialArguments::open(self : PartialArguments, entry : Entry) -> Unit {
  if !self.entries.contains(self.key) {
    self.order.push(self.key)
  }
  self.entries[self.key] = entry
  self.current = Some(entry)
}

///|
/// Source: `partial-json.ts:722` `beginValue`.
fn PartialArguments::begin_value(
  self : PartialArguments,
  c : Char,
  at : Int,
) -> Unit {
  if is_whitespace(c) {
    return
  }
  if c == '"' {
    self.open(
      EString(StrEntry::{
        start: at + 1,
        end: -1,
        needs_decoding: false,
        invalid_at: None,
        length: None,
        text: None,
        prefixes: None,
      }),
    )
    self.escape = false
    self.mode = Str
    return
  }
  if c == '}' || c == ',' || c == ':' || c == ']' {
    self.fail()
    return
  }
  self.open(
    EValue(ValEntry::{ start: at, end: -1, parsed: None, invalid: false, }),
  )
  if c == '{' || c == '[' {
    self.mode = Nested
    self.nested_ends.clear()
    self.nested_ends.push(if c == '{' { '}' } else { ']' })
    self.nested_in_string = false
    self.escape = false
    return
  }
  self.mode = Scalar
}

///|
/// Source: `partial-json.ts:750` `stepScalar`.
fn PartialArguments::step_scalar(
  self : PartialArguments,
  c : Char,
  at : Int,
) -> Unit {
  if c != ',' && c != '}' && !is_whitespace(c) {
    return
  }
  self.close_value(at)
  self.mode = if c == ',' {
    KeyOnly
  } else if c == '}' {
    Closed
  } else {
    CommaOrEnd
  }
}

///|
/// Source: `partial-json.ts:759` `stepNested`.
fn PartialArguments::step_nested(
  self : PartialArguments,
  c : Char,
  at : Int,
) -> Unit {
  if self.nested_in_string {
    self.nested_in_string = false
    return
  }
  if c == '"' {
    self.nested_in_string = true
    return
  }
  if c == '{' || c == '[' {
    self.nested_ends.push(if c == '{' { '}' } else { ']' })
    return
  }
  if c == '}' || c == ']' {
    match self.nested_ends.pop() {
      Some(expected) if expected == c => ()
      _ => {
        self.fail()
        return
      }
    }
    if self.nested_ends.is_empty() {
      self.close_value(at + 1)
      self.mode = CommaOrEnd
    }
  }
}

///|
/// Source: `partial-json.ts:776` `closeValue`.
fn PartialArguments::close_value(self : PartialArguments, end : Int) -> Unit {
  match self.current {
    Some(EValue(entry)) => entry.end = end
    _ => abort("unreachable: a closing value holds a value entry")
  }
  self.current = None
}

///|
/// Structural comparison of two views by their source alone: `chunks`,
/// `object`, and `sealed` are the only enumerable fields on the TS class, so
/// scan progress, located fields, and remembered reads do not participate,
/// however far each view has been read.
/// Source: `partial-json.ts:108-115` — the class field block.
pub impl Eq for PartialArguments with fn equal(a, b) {
  a.chunks == b.chunks &&
  a.sealed_ == b.sealed_ &&
  (match (a.object, b.object) {
    (None, None) => true
    (Some(left), Some(right)) => left == right
    _ => false
  })
}

///|
/// Parse one closed JSON range, mapping a parse failure to `None`.
/// Source: `partial-json.ts:445-458` `valueNow`'s `JSON.parse` — core's
/// parser rejects unpaired surrogate escapes that JavaScript accepts (see the
/// file header).
fn parse_json_opt(text : String) -> Json? {
  Some(@json.parse(text[:])) catch {
    _ => None
  }
}

///|
/// Decode one closed escaped string body (no surrounding quotes) with JSON
/// escape semantics; `None` when the body is not decodable. Replaces the
/// `JSON.parse('"..."')` calls for keys (`partial-json.ts:697`) and, per the
/// file header, stands in for the closed-string fast path of `textNow`.
fn decode_escaped_key(raw : String) -> String? {
  let out : Array[Char] = []
  let mut i = 0
  while i < raw.length() {
    let c = raw.unsafe_get(i).unsafe_to_char()
    if c == '\\' {
      if i + 1 >= raw.length() {
        return None
      }
      let escape = raw.unsafe_get(i + 1).unsafe_to_char()
      match escape {
        '"' | '\\' | '/' => {
          out.push(escape)
          i += 2
        }
        'b' => {
          out.push('\u{8}')
          i += 2
        }
        'f' => {
          out.push('\u{c}')
          i += 2
        }
        'n' => {
          out.push('\n')
          i += 2
        }
        'r' => {
          out.push('\r')
          i += 2
        }
        't' => {
          out.push('\t')
          i += 2
        }
        'u' => {
          if i + 6 > raw.length() {
            return None
          }
          let mut value = 0
          let mut valid = true
          for j in (i + 2)..<(i + 6) {
            let digit = hex_value(raw.unsafe_get(j).unsafe_to_char())
            if digit < 0 {
              valid = false
            } else {
              value = value * 16 + digit
            }
          }
          if !valid {
            return None
          }
          out.push(value.unsafe_to_char())
          i += 6
        }
        _ => return None
      }
    } else if c.to_int() < 0x20 {
      return None
    } else {
      out.push(c)
      i += 1
    }
  }
  Some(String::from_array(out))
}

///|
/// The simple single-character escapes; `None` for anything else, matching
/// `SIMPLE_ESCAPES[type]` yielding `undefined`.
/// Source: `partial-json.ts:61-63` `SIMPLE_ESCAPES`.
fn simple_escape(escape : Char) -> Char? {
  match escape {
    '"' => Some('"')
    '\\' => Some('\\')
    '/' => Some('/')
    'b' => Some('\u{8}')
    'f' => Some('\u{c}')
    'n' => Some('\n')
    'r' => Some('\r')
    't' => Some('\t')
    _ => None
  }
}

///|
/// Whether `c` is one of the four JSON whitespace characters.
/// Source: `partial-json.ts:65` `isWhitespace`.
fn is_whitespace(c : Char) -> Bool {
  c == ' ' || c == '\n' || c == '\r' || c == '\t'
}

///|
/// The hex value of `c`, or `-1`. Source: `partial-json.ts:69` `isHex`.
fn hex_value(c : Char) -> Int {
  if c >= '0' && c <= '9' {
    c.to_int() - 0x30
  } else if c >= 'a' && c <= 'f' {
    c.to_int() - 0x57
  } else if c >= 'A' && c <= 'F' {
    c.to_int() - 0x37
  } else {
    -1
  }
}

///|
/// The index of the first `"` at or after `from`, or `-1`.
/// Source: `partial-json.ts:577` `fragment.indexOf('"', at)`.
fn index_of_char_from(text : String, ch : Char, from : Int) -> Int {
  let mut i = from
  while i < text.length() {
    if text.unsafe_get(i).unsafe_to_char() == ch {
      return i
    }
    i += 1
  }
  -1
}

///|
/// Whether [`from`, `end`) holds a backslash or a control character — the
/// CONTENT_ESCAPE test (`/[\\\u0000-\u001f]/u`).
/// Source: `partial-json.ts:67` `CONTENT_ESCAPE`, used at `partial-json.ts:584`.
fn has_content_escape(text : String, from : Int, end : Int) -> Bool {
  let mut i = from
  while i < end {
    let c = text.unsafe_get(i).unsafe_to_char()
    if c == '\\' || c.to_int() < 0x20 {
      return true
    }
    i += 1
  }
  false
}

///|
/// Assemble the code units [`start`, `end`) into a `String`, preserving lone
/// surrogate halves a bounded read may stop on. Source: the JavaScript
/// `String.prototype.slice` semantics `partial-json.ts:432` and
/// `partial-json.ts:474` rely on; MoonBit `StringView` slicing rejects a
/// boundary that splits a surrogate pair.
fn take_units_from(unit_at : (Int) -> UInt16, start : Int, end : Int) -> String {
  if start >= end {
    return ""
  }
  String::from_array(
    Array::makei(end - start, index => unit_at(start + index).unsafe_to_char()),
  )
}

///|
/// `ceil(a / b)` for `b >= 1` under truncating division.
/// Source: `partial-json.ts:300` `Math.ceil((length + offset) / step)`.
fn ceil_div(a : Int, b : Int) -> Int {
  let quotient = a / b
  if quotient * b < a {
    quotient + 1
  } else {
    quotient
  }
}

///|
/// Source: `Math.min` over integers.
fn minimum(a : Int, b : Int) -> Int {
  if a < b {
    a
  } else {
    b
  }
}
