// Blackbox tests for the lazily scanned top-level-field view over streaming
// or incomplete JSON object text.
//
// Cases mirror `packages/util/values/tests/partial-json.spec.ts`; every test
// name cites its spec line.
//
// Deviations from the TS source, all deliberate — not ported, per case kind:
// - Call-count spies (`vi.spyOn(String.prototype.indexOf)` at spec:114,
//   `JSON.parse` at spec:218/288/1230, `Array.prototype.join` at spec:261):
//   MoonBit cannot observe calls into its core; the behavioral assertions of
//   those cases are ported and the spy counts declared here.
// - Prototype-pollution guards (`expect('polluted' in {}).toBe(false)` at
//   spec:202 and spec:463): JavaScript prototype-chain semantics have no
//   MoonBit counterpart; the surrounding cases are ported without them.
// - `fromObject(undefined)` at spec:187: `undefined` is not a `Json`.
// - `stringLength('c', { step: 2.9 })` at spec:828: the fractional step only
//   exercises `Math.floor`; the port's `Int` options take the floored 2.
// - Realm-intrinsic checks: they live in `src/index.ts`, not this spec.
//
// Structural adaptations: `PartialArguments.EMPTY` is `empty()`; `toBe` on
// `settle`'s return is `physical_equal`, other `toEqual`/`toStrictEqual` on
// views is the port's structural `Eq`; snapshots compare through derived `Eq`
// because `assert_eq` would need `@debug.Debug` on `Json` payloads.

///|
priv struct FieldView {
  has : Bool
  complete : Bool
  length : Int?
  prefix : String?
  exceeds : Bool
  text : String?
  value : Json?
} derive(Eq)

///|
priv struct ViewSnapshot {
  invalid : Bool
  closed : Bool
  keys : Array[String]
  fields : Array[(String, FieldView)]
} derive(Eq)

///|
/// Read every answer for `keys` (default: the view's own keys); on a
/// streaming view this also registers the reads.
/// Source: `partial-json.spec.ts:49` `snapshotOf`.
fn snapshot_of(view : @util.PartialArguments) -> ViewSnapshot {
  snapshot_of_keys(view, view.keys())
}

///|
fn snapshot_of_keys(
  view : @util.PartialArguments,
  keys : Array[String],
) -> ViewSnapshot {
  let fields = keys.map(key => {
    let length = view.string_length(key)
    let prefix = view.text_prefix(key, 4)
    let exceeds = view.string_exceeds(key, 4)
    let text = view.text(key)
    let value = view.value(key)
    (
      key,
      FieldView::{
        has: view.has(key),
        complete: view.complete(key),
        length,
        prefix,
        exceeds,
        text,
        value,
      },
    )
  })
  { invalid: view.invalid(), closed: view.closed(), keys: view.keys(), fields, }
}

///|
/// Source: `partial-json.spec.ts:36` `streamed`.
fn streamed(chunks : Array[String]) -> @util.PartialArguments {
  let view = @util.PartialArguments::new()
  for chunk in chunks {
    append_quietly(view, chunk)
  }
  view
}

///|
fn append_quietly(view : @util.PartialArguments, fragment : String) -> Unit {
  view.append(fragment) catch {
    _ => abort("unexpected refusal to append to an unsealed view")
  }
}

///|
/// Source: `partial-json.spec.ts:43` `appendAndRefresh`.
fn append_and_refresh(view : @util.PartialArguments, fragment : String) -> Bool {
  append_quietly(view, fragment)
  view.refresh()
}

///|
/// The refusal `append` raises on a sealed view, as the message the TS spec
/// asserts with `toThrow('cannot append to a sealed view')`.
/// Source: `partial-json.spec.ts:104` and siblings.
fn sealed_append_refused(view : @util.PartialArguments) -> Bool {
  try {
    view.append("")
    false
  } catch {
    @util.AppendToSealedView => true
  }
}

///|
/// Parse JSON the way the spec's `JSON.parse` calls do.
fn parse_json(text : String) -> Json {
  @json.parse(text[:]) catch {
    error => abort("expected valid JSON: \{error}")
  }
}

///|
/// A string holding the single UTF-16 code unit `code`, for the lone-surrogate
/// answers JavaScript strings carry.
fn lone_surrogate(code : Int) -> String {
  String::from_array([code.unsafe_to_char()])
}

///|
/// Complete, valid objects exercising strings, escapes, scalars, nested
/// values, and whitespace. Source: `partial-json.spec.ts:7-14` `CLOSED_TEXTS`.
let closed_texts : Array[String] = [
  "{\"file_path\":\"src/a.ts\",\"content\":\"line 1\\nline \\\"2\\\"\\t\\u4e2d\\ud83d\\ude00\",\"n\":-1.5e3,\"t\":true}",
  " { \"skip\" : \"a\\\"}{b\\\\\" , \"todos\" : [ { \"content\" : \"x}\" } , [ [ ] ] ] , \"file_path\" : \"y\" , \"content\" : \"\\u00E9\" } ",
  "{\"n\":1 ,\"content\":\"\",\"m\":null}", "{\"o\":{\"k\":[1,2,{\"s\":\"\\u00e9)]\"}]},\"n\":-0.5e1}",
  "{\"file\\u005fpath\":\"x\",\"content\":\"a\\\\b\\/c\"}", "{\"__proto__\":{\"polluted\":true},\"constructor\":\"c\",\"a\":1}",
  "{}",
]

///|
/// Invalid structure or value contents, inspected by the full-reader oracle.
/// Source: `partial-json.spec.ts:16-24` `INVALID_TEXTS`.
let invalid_texts : Array[String] = [
  "{\"file_path\":\"ab\\q\"}", "{\"file_path\":\"ab\\u12G4\"}", "{\"file_path\":\"ab\nc\"}",
  "{\"file_path\":\"ab\tc\"}", "{\"a\":[1,{\"b\":tru}]}", "{\"n\":1.}", "{\"a\":\"b\" x",
]

///|
/// A string of the code units [`start`, `end`) of `text`. StringView slicing
/// rejects boundaries that split a surrogate pair; streamed chunks and bounded
/// prefixes may legitimately land there, exactly as JavaScript slices do.
fn unit_slice(text : String, start : Int, end : Int) -> String {
  if start >= end {
    return ""
  }
  String::from_array(
    Array::makei(end - start, index => {
      text.unsafe_get(start + index).unsafe_to_char()
    }),
  )
}

///|
/// Cut `text` into consecutive slices whose sizes come from `next_size`.
/// Source: `partial-json.spec.ts:27` `slices`.
fn slices(text : String, next_size : () -> Int) -> Array[String] {
  let out : Array[String] = []
  let mut index = 0
  while index < text.length() {
    let size = next_size()
    let end = if index + size < text.length() {
      index + size
    } else {
      text.length()
    }
    out.push(unit_slice(text, index, end))
    index += size
  }
  out
}

///|
/// Deterministic slice sizes in 1..3 (mulberry32), so a failing split is
/// reproducible from its seed. Source: `partial-json.spec.ts:36`
/// `seededSizes`.
fn seeded_sizes(seed : Int) -> () -> Int {
  let mut state = seed.reinterpret_as_uint()
  fn() {
    state = state + 0x6d2b79f5U
    let mut t = state
    t = (t ^ (t >> 15)) * (t | 1U)
    t = t ^ (t + (t ^ (t >> 7)) * (t | 61U))
    ((t ^ (t >> 14)) % 3U).reinterpret_as_int() + 1
  }
}

///|
test "reports sealing independently of object closure and preserves append rejection (partial-json.spec.ts:97)" {
  let view = streamed(["{\"a\":\"value\"}"])
  assert_true(view.closed())
  assert_false(view.is_sealed())
  append_quietly(view, " ")
  let settled = view.settle("{\"a\":\"value\"} ")
  assert_true(physical_equal(settled, view))
  assert_true(view.is_sealed())
  assert_true(sealed_append_refused(view))
  assert_true(@util.PartialArguments::empty().is_sealed())
  assert_true(
    @util.PartialArguments::from_text("{\"a\":\"unfinished").is_sealed(),
  )
  let partial = streamed(["{\"a\":\"old"])
  assert_true(partial.settle("{\"a\":\"new\"}").is_sealed())
  assert_false(partial.is_sealed())
}

///|
test "reads sealing without scanning or observing streamed text (partial-json.spec.ts:112)" {
  // The spec asserts `isSealed` runs no scan by spying on
  // String.prototype.indexOf; MoonBit cannot count calls into its core, so
  // only the behavioral half is ported.
  let view = streamed(["{\"a\":\"value"])
  assert_false(view.is_sealed())
  append_quietly(view, " grows\"}")
  assert_false(view.refresh())
}

///|
test "EMPTY answers every reader with absence and refuses appends (partial-json.spec.ts:129)" {
  let empty = @util.PartialArguments::empty()
  assert_eq(empty.keys(), [])
  assert_false(empty.has("x"))
  assert_false(empty.complete("x"))
  assert_true(empty.string_length("x") is None)
  assert_true(empty.text("x") is None)
  assert_true(empty.value("x") is None)
  assert_false(empty.invalid())
  assert_true(sealed_append_refused(empty))
}

///|
test "reports every sealed view as closed, whatever its text says (partial-json.spec.ts:141)" {
  assert_true(@util.PartialArguments::empty().closed())
  assert_true(@util.PartialArguments::from_object(Json::number(1)).closed())
  assert_true(@util.PartialArguments::from_object(Json::null()).closed())
  for text in closed_texts {
    assert_true(@util.PartialArguments::from_text(text).closed())
  }
  for text in invalid_texts {
    assert_true(@util.PartialArguments::from_text(text).closed())
  }
  for text in ["", "{\"a\":1"] {
    assert_true(@util.PartialArguments::from_text(text).closed())
  }
}

///|
test "never answers with inherited Object.prototype members (partial-json.spec.ts:150)" {
  // The prototype-chain rationale is JavaScript-only; the assertions are kept
  // as ordinary absence checks over a map without those keys.
  let views = [
    @util.PartialArguments::empty(),
    @util.PartialArguments::from_object(Json::object({ "a": Json::number(1) })),
  ]
  for view in views {
    for key in ["constructor", "__proto__", "toString", "hasOwnProperty"] {
      assert_false(view.has(key))
      assert_false(view.complete(key))
      assert_true(view.value(key) is None)
      assert_true(view.text(key) is None)
      assert_true(view.string_length(key) is None)
    }
  }
}

///|
test "fromObject reads strings and other values straight from the parsed object (partial-json.spec.ts:162)" {
  let view = @util.PartialArguments::from_object(
    Json::object({
      "file_path": Json::string("src/a.ts"),
      "empty": Json::string(""),
      "n": Json::number(12.5),
      "z": Json::null(),
      "o": Json::object({ "k": Json::array([Json::number(1)]) }),
      "a": Json::array([Json::number(1), Json::string("x")]),
    }),
  )
  assert_eq(view.keys(), ["file_path", "empty", "n", "z", "o", "a"])
  assert_eq(view.string_length("file_path"), Some(8))
  assert_eq(view.text("file_path"), Some("src/a.ts"))
  assert_true(view.value("file_path") is None)
  assert_eq(view.string_length("empty"), Some(0))
  assert_eq(view.text("empty"), Some(""))
  assert_true(view.value("n") == Some(Json::number(12.5)))
  assert_true(view.value("z") == Some(Json::null()))
  assert_true(
    view.value("o") ==
    Some(Json::object({ "k": Json::array([Json::number(1)]) })),
  )
  assert_true(
    view.value("a") == Some(Json::array([Json::number(1), Json::string("x")])),
  )
  assert_true(view.string_length("n") is None)
  assert_true(view.text("n") is None)
  for key in view.keys() {
    assert_true(view.has(key))
    assert_true(view.complete(key))
  }
  assert_false(view.has("missing"))
  assert_false(view.complete("missing"))
  assert_true(view.value("missing") is None)
  assert_false(view.invalid())
  assert_true(sealed_append_refused(view))
}

///|
test "fromObject treats anything but an object as a call without fields (partial-json.spec.ts:187)" {
  // TS also passes `undefined`; it is not a `Json` and is declared in the
  // file header.
  let inputs : Array[Json] = [
    Json::null(),
    Json::string("str"),
    Json::number(42),
    Json::boolean(true),
    Json::array([Json::number(1), Json::number(2)]),
  ]
  for input in inputs {
    let view = @util.PartialArguments::from_object(input)
    assert_eq(view.keys(), [])
    assert_false(view.has("0"))
    assert_true(view.value("0") is None)
  }
}

///|
test "fromText answers exactly like fromObject over the parsed text, and refuses appends (partial-json.spec.ts:196)" {
  for text in closed_texts {
    let from_text = @util.PartialArguments::from_text(text)
    let parsed = @util.PartialArguments::from_object(parse_json(text))
    assert_true(snapshot_of(from_text) == snapshot_of(parsed))
    assert_true(sealed_append_refused(from_text))
  }
}

///|
test "fromText reports invalid contents when read and retains independent fields (partial-json.spec.ts:205)" {
  for text in invalid_texts {
    assert_true(snapshot_of(@util.PartialArguments::from_text(text)).invalid)
  }
  let view = @util.PartialArguments::from_text("{\"n\":1,\"b\":tru}")
  assert_false(view.invalid())
  assert_true(view.value("n") == Some(Json::number(1)))
  assert_true(view.has("b"))
  assert_true(view.complete("b"))
  assert_true(view.value("b") is None)
  assert_true(view.invalid())
  assert_false(view.complete("b"))
}

///|
test "scans nothing until a reader asks (partial-json.spec.ts:217)" {
  // The spec counts JSON.parse calls with a spy; MoonBit cannot, so the
  // laziness is asserted through the readers' answers alone.
  let sealed_view = @util.PartialArguments::from_text("{\"todos\":[1],\"n\":2}")
  let streaming = @util.PartialArguments::new()
  assert_false(append_and_refresh(streaming, "{\"todos\":[1],"))
  assert_false(append_and_refresh(streaming, "\"n\":2}"))
  assert_eq(sealed_view.keys(), ["todos", "n"])
  assert_true(sealed_view.has("todos"))
  assert_true(sealed_view.complete("todos"))
  assert_false(sealed_view.invalid())
  assert_eq(streaming.keys(), ["todos", "n"])
  assert_true(streaming.has("todos"))
  assert_true(streaming.complete("todos"))
  assert_true(streaming.value("todos") == Some(Json::array([Json::number(1)])))
  let todos = streaming.value("todos")
  assert_true(streaming.value("todos") == todos)
  assert_true(streaming.value("n") == Some(Json::number(2)))
}

///|
test "seals matching chunks without joining and retains previously read values (partial-json.spec.ts:250)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"command\":\"a\\u4e")
  assert_eq(view.text("command"), Some("a"))
  assert_eq(view.string_length("command"), Some(1))
  assert_eq(view.text_prefix("command", 2), Some("a"))
  assert_false(view.complete("command"))
  append_quietly(view, "2d\",\"todos\":[1]}")
  let todos = view.value("todos")
  assert_true(todos == Some(Json::array([Json::number(1)])))
  let final_text = "{\"command\":\"a\\u4e2d\",\"todos\":[1]}"
  let settled = view.settle(final_text)
  // The spec spies on Array.prototype.join to assert the fragments were not
  // joined; MoonBit cannot count that, and the identity, cache, and
  // refresh assertions below carry the same facts.
  assert_true(physical_equal(settled, view))
  assert_true(view == @util.PartialArguments::from_text(final_text))
  assert_eq(view.text("command"), Some("a中"))
  assert_eq(view.string_length("command"), Some(2))
  assert_eq(view.text_prefix("command", 2), Some("a中"))
  assert_true(view.complete("command"))
  assert_true(view.value("todos") == todos)
  assert_true(view.closed())
  assert_false(view.invalid())
  assert_true(view.refresh())
  assert_false(view.refresh())
  assert_true(physical_equal(view.settle(final_text), view))
  assert_true(sealed_append_refused(view))
}

///|
test "leaves matching unread containers unparsed until requested after settlement (partial-json.spec.ts:286)" {
  let view = streamed(["{\"items\":", "[1,2]}"])
  assert_true(physical_equal(view.settle("{\"items\":[1,2]}"), view))
  assert_eq(view.keys(), ["items"])
  assert_true(view.has("items"))
  assert_true(view.complete("items"))
  // The spec proves the container was not parsed during settle by spying on
  // JSON.parse; the value read below is the behavioral half.
  assert_true(
    view.value("items") == Some(Json::array([Json::number(1), Json::number(2)])),
  )
}

///|
test "uses final text after conflicting or missing deltas without changing the streaming view (partial-json.spec.ts:306)" {
  let cases : Array[(String, Array[String], String, String, String)] = [
    ("same-length conflicting text", ["x\"}"], "{\"a\":\"y\"}", "x", "y"),
    ("missing deltas", ["x"], "{\"a\":\"xy\"}", "x", "xy"),
    ("duplicate deltas", ["x", "x\"}"], "{\"a\":\"x\"}", "xx", "x"),
  ]
  for case_ in cases {
    let (label, tail, final_text, before, after) = case_
    let view = @util.PartialArguments::new()
    append_quietly(view, "{\"a\":\"")
    assert_eq(view.text("a"), Some(""))
    assert_eq(view.text_prefix("a", 1), Some(""))
    for chunk in tail {
      append_quietly(view, chunk)
    }
    assert_eq(view.text("a"), Some(before))
    let chunks : Array[String] = ["{\"a\":\""]
    for chunk in tail {
      chunks.push(chunk)
    }
    let original = streamed(chunks)
    let settled = view.settle(final_text)
    assert_false(physical_equal(settled, view))
    assert_true(settled == @util.PartialArguments::from_text(final_text))
    assert_eq(settled.text("a"), Some(after))
    assert_eq(settled.string_length("a"), Some(after.length()))
    assert_true(settled.closed())
    assert_false(settled.refresh())
    assert_true(view == original)
    assert_eq(view.text("a"), Some(before))
    assert_true(view.refresh())
    assert_false(view.refresh())
    append_quietly(view, " ")
    assert_true(sealed_append_refused(settled))
    ignore(label)
  }
}

///|
test "does not carry an invalid reader cache into corrected authoritative text (partial-json.spec.ts:329)" {
  let view = streamed(["{\"a\":\"ab\\q\"}"])
  assert_eq(view.text("a"), Some("ab"))
  assert_true(view.invalid())
  let settled = view.settle("{\"a\":\"ab\\n\"}")
  assert_false(physical_equal(settled, view))
  assert_eq(settled.text("a"), Some("ab\n"))
  assert_true(settled.complete("a"))
  assert_false(settled.invalid())
  assert_eq(view.text("a"), Some("ab"))
  assert_true(view.invalid())
}

///|
test "seals empty text and uses authoritative text for an object-backed view (partial-json.spec.ts:342)" {
  let empty = streamed(["", ""])
  assert_true(physical_equal(empty.settle(""), empty))
  assert_true(empty.closed())
  assert_eq(empty.keys(), [])
  assert_true(empty == @util.PartialArguments::from_text(""))
  assert_true(sealed_append_refused(empty))
  let object_view = @util.PartialArguments::from_object(
    Json::object({ "a": Json::string("old") }),
  )
  let settled = object_view.settle("{\"a\":\"new\"}")
  assert_false(physical_equal(settled, object_view))
  assert_eq(settled.text("a"), Some("new"))
  assert_eq(object_view.text("a"), Some("old"))
}

///|
fn check_source_equality(text : String) -> Unit raise {
  let read = @util.PartialArguments::from_text(text)
  let _ = snapshot_of(read)
  let fresh = @util.PartialArguments::from_text(text)
  assert_true(read == fresh)
  assert_true(fresh == read)
  let eager = @util.PartialArguments::new()
  let _ = snapshot_of_keys(eager, fresh.keys())
  append_quietly(eager, text)
  let untouched = streamed([text])
  assert_true(eager == untouched)
}

///|
test "compares two views by their source alone, however far each has been read (partial-json.spec.ts:358)" {
  for text in closed_texts {
    check_source_equality(text)
  }
  for text in invalid_texts {
    check_source_equality(text)
  }
  let payload : Json = Json::object({
    "file_path": Json::string("src/a.ts"),
    "n": Json::number(1),
  })
  let read_object = @util.PartialArguments::from_object(payload)
  let _ = snapshot_of(read_object)
  assert_true(read_object == @util.PartialArguments::from_object(payload))
}

///|
test "distinguishes a streaming view from a sealed view of the same text even though every reader agrees (partial-json.spec.ts:379)" {
  let text = "{\"file_path\":\"src/a.ts\",\"content\":\"a\\nb\",\"n\":1,\"todos\":[{\"content\":\"x\"}]}"
  let sealed_view = @util.PartialArguments::from_text(text)
  let streaming = streamed(slices(text, seeded_sizes(3)))
  assert_false(streaming == sealed_view)
  assert_true(snapshot_of(streaming) == snapshot_of(sealed_view))
  assert_true(streaming.closed())
}

///|
test "distinguishes views of different sources (partial-json.spec.ts:389)" {
  assert_false(
    @util.PartialArguments::from_text("{\"a\":1}") ==
    @util.PartialArguments::from_text("{\"a\":2}"),
  )
  assert_false(
    @util.PartialArguments::from_text("{\"a\":1}") ==
    @util.PartialArguments::from_text("{\"a\":1} "),
  )
  assert_false(
    @util.PartialArguments::from_object(Json::object({ "a": Json::number(1) })) ==
    @util.PartialArguments::from_object(Json::object({ "a": Json::number(2) })),
  )
  assert_false(
    @util.PartialArguments::from_text("{}") == @util.PartialArguments::empty(),
  )
}

///|
test "distinguishes an open string, a closed string, a pending value, a closed value, and an absent key (partial-json.spec.ts:398)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"file_path\":\"ab")
  assert_eq(view.keys(), ["file_path"])
  assert_true(view.has("file_path"))
  assert_false(view.complete("file_path"))
  assert_eq(view.string_length("file_path"), Some(2))
  assert_eq(view.text("file_path"), Some("ab"))
  assert_true(view.value("file_path") is None)
  append_quietly(view, "\",\"content\":\"xy")
  assert_true(view.complete("file_path"))
  assert_eq(view.text("file_path"), Some("ab"))
  assert_false(view.complete("content"))
  assert_eq(view.string_length("content"), Some(2))
  assert_eq(view.text("content"), Some("xy"))
  append_quietly(view, "\",\"n\":12")
  assert_eq(view.keys(), ["file_path", "content", "n"])
  assert_true(view.has("n"))
  assert_false(view.complete("n"))
  assert_true(view.value("n") is None)
  assert_true(view.string_length("n") is None)
  assert_true(view.text("n") is None)
  append_quietly(view, "}")
  assert_true(view.complete("n"))
  assert_true(view.value("n") == Some(Json::number(12)))
  assert_false(view.has("missing"))
  assert_false(view.complete("missing"))
  assert_true(view.string_length("missing") is None)
  assert_true(view.text("missing") is None)
  assert_true(view.value("missing") is None)
  assert_false(view.invalid())
}

///|
test "reports every top-level field of a finished object (partial-json.spec.ts:434)" {
  let view = streamed([
    "{\"file_path\":\"src/a.ts\",\"content\":\"hello\",\"n\":1,\"o\":{\"file_path\":\"inner\"},\"a\":[1,2]}",
  ])
  assert_eq(view.keys(), ["file_path", "content", "n", "o", "a"])
  assert_eq(view.text("file_path"), Some("src/a.ts"))
  assert_eq(view.string_length("file_path"), Some(8))
  assert_eq(view.string_length("content"), Some(5))
  assert_true(view.value("n") == Some(Json::number(1)))
  assert_true(
    view.value("o") ==
    Some(Json::object({ "file_path": Json::string("inner") })),
  )
  assert_true(
    view.value("a") == Some(Json::array([Json::number(1), Json::number(2)])),
  )
  assert_true(view.text("o") is None)
  assert_true(view.value("file_path") is None)
  for key in view.keys() {
    assert_true(view.complete(key))
  }
  assert_false(view.invalid())
}

///|
test "treats \"__proto__\" and Object.prototype member names as ordinary keys (partial-json.spec.ts:449)" {
  let flat = streamed(["{\"__proto__\":\"x\",\"constructor\":\"c\",\"a\":1}"])
  assert_eq(flat.keys(), ["__proto__", "constructor", "a"])
  assert_true(flat.has("__proto__"))
  assert_eq(flat.text("__proto__"), Some("x"))
  assert_eq(flat.text("constructor"), Some("c"))
  assert_true(flat.value("a") == Some(Json::number(1)))
  let nested = streamed(["{\"__proto__\":{\"polluted\":true}}"])
  assert_eq(nested.keys(), ["__proto__"])
  assert_true(
    nested.value("__proto__") ==
    Some(Json::object({ "polluted": Json::boolean(true) })),
  )
  let parsed = @util.PartialArguments::from_object(
    parse_json("{\"__proto__\":{\"polluted\":true}}"),
  )
  assert_eq(parsed.keys(), ["__proto__"])
  assert_true(
    parsed.value("__proto__") ==
    Some(Json::object({ "polluted": Json::boolean(true) })),
  )
  // The spec's `'polluted' in {}` guards are JavaScript prototype-chain
  // assertions with no MoonBit counterpart; declared in the file header.
}

///|
test "reports numbers and literals once a comma, whitespace, or the closing brace ends them (partial-json.spec.ts:466)" {
  let by_comma = streamed([
    "{\"n\":12.5,\"b\":true,\"z\":null,\"file_path\":\"p\"}",
  ])
  assert_true(by_comma.value("n") == Some(Json::number(12.5)))
  assert_true(by_comma.value("b") == Some(Json::boolean(true)))
  assert_true(by_comma.value("z") == Some(Json::null()))
  assert_true(by_comma.has("z"))
  assert_true(by_comma.complete("z"))
  assert_eq(by_comma.text("file_path"), Some("p"))
  let by_brace = streamed(["{\"file_path\":\"p\",\"n\":-1e3}"])
  assert_true(by_brace.value("n") == Some(Json::number(-1000)))
  assert_false(by_brace.invalid())
  let by_whitespace = streamed(["{\"n\":1 ,\"file_path\":\"p\",\"m\":false\n}"])
  assert_true(by_whitespace.value("n") == Some(Json::number(1)))
  assert_true(by_whitespace.value("m") == Some(Json::boolean(false)))
  assert_false(by_whitespace.invalid())
  assert_true(streamed(["{\"n\":1 }"]).value("n") == Some(Json::number(1)))
}

///|
test "holds a number or literal open until its delimiter arrives (partial-json.spec.ts:486)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"n\":12")
  assert_true(view.has("n"))
  assert_false(view.complete("n"))
  assert_true(view.value("n") is None)
  append_quietly(view, ".5")
  assert_true(view.value("n") is None)
  append_quietly(view, ",")
  assert_true(view.complete("n"))
  assert_true(view.value("n") == Some(Json::number(12.5)))
  append_quietly(view, "\"t\":tru")
  assert_true(view.value("t") is None)
  append_quietly(view, "e}")
  assert_true(view.value("t") == Some(Json::boolean(true)))
  assert_false(view.invalid())
}

///|
test "parses a nested value when its matching bracket closes, ignoring brackets and escapes inside nested strings (partial-json.spec.ts:504)" {
  let todos = Json::array([
    Json::object({ "content": Json::string("x}") }),
    Json::object({ "content": Json::string("]\"\\") }),
    Json::array([Json::array([])]),
    Json::object({
      "deep": Json::object({
        "a": Json::array([
          Json::number(1),
          Json::object({ "b": Json::string("}") }),
        ]),
      }),
    }),
  ])
  let view = @util.PartialArguments::new()
  append_quietly(
    view, "{\"todos\":[{\"content\":\"x}\"},{\"content\":\"]\\\"\\\\\"},[[]],{\"deep\":{\"a\":[1,{\"b\":\"}\"}]}}",
  )
  assert_true(view.has("todos"))
  assert_false(view.complete("todos"))
  assert_true(view.value("todos") is None)
  assert_false(view.has("content"))
  append_quietly(view, "]")
  assert_true(view.complete("todos"))
  assert_true(view.value("todos") == Some(todos))
  append_quietly(view, ",\"file_path\":\"y\"}")
  assert_eq(view.keys(), ["todos", "file_path"])
  assert_eq(view.text("file_path"), Some("y"))
  assert_false(view.invalid())
}

///|
test "reports a string whose quotes, backslashes, and braces are escaped by decoded length and text (partial-json.spec.ts:521)" {
  let view = streamed(["{\"skip\":\"a\\\"}{b\\\\\",\"file_path\":\"x\"}"])
  assert_eq(view.string_length("skip"), Some(6))
  assert_eq(view.text("skip"), Some("a\"}{b\\"))
  assert_eq(view.text("file_path"), Some("x"))
  assert_false(view.invalid())
}

///|
test "keeps a split escape inside its string field (partial-json.spec.ts:535)" {
  let cases : Array[(String, String, String, String)] = [
    (
      "odd backslash run", "{\"command\":\"a\\\\", "\\\"b\",\"later\":\"ok\"}", "a\\\"b",
    ),
    (
      "even backslash run", "{\"command\":\"a\\\\", "\\\\\",\"later\":\"ok\"}", "a\\\\",
    ),
    (
      "Unicode quote", "{\"command\":\"a\\u00", "22b\",\"later\":\"ok\"}", "a\"b",
    ),
  ]
  for case_ in cases {
    let (label, head, tail, expected) = case_
    let view = @util.PartialArguments::new()
    append_quietly(view, head)
    assert_eq(view.keys(), ["command"])
    assert_false(view.complete("command"))
    assert_false(view.has("later"))
    let _ = view.text("command")
    let _ = view.string_length("command")
    append_quietly(view, tail)
    assert_eq(view.keys(), ["command", "later"])
    assert_true(view.complete("command"))
    assert_eq(view.text("command"), Some(expected))
    assert_eq(view.string_length("command"), Some(expected.length()))
    assert_eq(view.text("later"), Some("ok"))
    assert_false(view.invalid())
    ignore(label)
  }
}

///|
test "keeps escaped nested quotes inside an unread container across one-character chunks (partial-json.spec.ts:552)" {
  let text = "{\"items\":[\"a\\\\\\\"b\",\"a\\\\\\\\\",\"\\u0022\"],\"later\":\"ok\"}"
  let view = @util.PartialArguments::new()
  for i in 0..<text.length() {
    append_quietly(view, text[i:i + 1].to_owned())
    let _ = view.keys()
  }
  assert_eq(view.keys(), ["items", "later"])
  assert_true(view.complete("items"))
  assert_eq(view.text("later"), Some("ok"))
  let expected = Json::array([
    Json::string("a\\\"b"),
    Json::string("a\\\\"),
    Json::string("\""),
  ])
  assert_true(view.value("items") == Some(expected))
  assert_false(view.invalid())
}

///|
test "decodes every simple escape (partial-json.spec.ts:566)" {
  let view = streamed(["{\"file_path\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"}"])
  assert_eq(view.string_length("file_path"), Some(8))
  assert_eq(view.text("file_path"), Some("\"\\/\u{8}\u{c}\n\r\t"))
}

///|
test "decodes \\uXXXX escapes in either hex case (partial-json.spec.ts:572)" {
  let view = streamed(["{\"file_path\":\"\\u4E2D\\u00e9\"}"])
  assert_eq(view.string_length("file_path"), Some(2))
  assert_eq(view.text("file_path"), Some("中é"))
}

///|
test "decodes a \\uXXXX escape split across appends, whether the text was read before or only after (partial-json.spec.ts:578)" {
  let chunkings : Array[Array[String]] = [
    ["{\"file_path\":\"\\u4e", "2d\"}"],
    ["{\"file_path\":\"\\", "u", "4", "e2", "d\"}"],
  ]
  for chunks in chunkings {
    let lazy_view = streamed(chunks)
    assert_eq(lazy_view.text("file_path"), Some("中"))
    assert_eq(lazy_view.string_length("file_path"), Some(1))
    let eager = @util.PartialArguments::new()
    assert_true(eager.text("file_path") is None)
    for chunk in chunks {
      let _ = append_and_refresh(eager, chunk)
    }
    assert_eq(eager.text("file_path"), Some("中"))
    assert_eq(eager.string_length("file_path"), Some(1))
  }
}

///|
test "decodes a surrogate pair of two \\u escapes into one code point counted as two UTF-16 units (partial-json.spec.ts:593)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"file_path\":\"\\ud83d")
  assert_eq(view.text("file_path"), Some(lone_surrogate(0xd83d)))
  assert_eq(view.string_length("file_path"), Some(1))
  append_quietly(view, "\\ude00\"}")
  assert_eq(view.text("file_path"), Some("😀"))
  assert_eq(view.string_length("file_path"), Some(2))
  let closed = @util.PartialArguments::from_text(
    "{\"content\":\"\\u00e9\\ud83d\\ude00\"}",
  )
  assert_eq(closed.string_length("content"), Some(3))
}

///|
test "decodes the streamed prefix on first read, including complete escapes, then keeps it current (partial-json.spec.ts:606)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"file_path\":\"a\\n\\u4e2d\\\"x")
  assert_eq(view.text("file_path"), Some("a\n中\"x"))
  assert_eq(view.string_length("file_path"), Some(5))
  append_quietly(view, "y\"}")
  assert_eq(view.text("file_path"), Some("a\n中\"xy"))
  assert_true(view.complete("file_path"))
}

///|
test "drops an escape still in flight from the first read and completes it later (partial-json.spec.ts:621)" {
  let cases : Array[(String, String, String)] = [
    ("{\"file_path\":\"a\\", "n\"}", "a\n"),
    ("{\"file_path\":\"a\\u", "4e2d\"}", "a中"),
    ("{\"file_path\":\"a\\u4e", "2d\"}", "a中"),
  ]
  for case_ in cases {
    let (head, tail, decoded) = case_
    let view = @util.PartialArguments::new()
    append_quietly(view, head)
    assert_eq(view.text("file_path"), Some(decoded[:1].to_owned()))
    assert_eq(view.string_length("file_path"), Some(1))
    append_quietly(view, tail)
    assert_eq(view.text("file_path"), Some(decoded))
    assert_eq(view.string_length("file_path"), Some(decoded.length()))
    assert_true(view.complete("file_path"))
  }
}

///|
test "decodes a closed string in one step on first read (partial-json.spec.ts:632)" {
  let view = @util.PartialArguments::from_text(
    "{\"file_path\":\"a\\n\\u4e2d\\ud83d\\ude00\"}",
  )
  assert_eq(view.text("file_path"), Some("a\n中😀"))
  assert_eq(view.text("file_path"), Some("a\n中😀"))
  assert_eq(view.string_length("file_path"), Some(5))
}

///|
test "returns the prefix before an invalid simple escape, whether the text is first read before, at, or after the failure (partial-json.spec.ts:639)" {
  let text = "{\"file_path\":\"ab\\q\"}"
  let lazy_view = @util.PartialArguments::from_text(text)
  assert_eq(lazy_view.text("file_path"), Some("ab"))
  assert_eq(lazy_view.string_length("file_path"), Some(2))
  assert_true(lazy_view.invalid())
  assert_false(lazy_view.complete("file_path"))
  let read_before_key = @util.PartialArguments::new()
  assert_true(read_before_key.text("file_path") is None)
  assert_true(append_and_refresh(read_before_key, text))
  assert_eq(read_before_key.text("file_path"), Some("ab"))
  assert_eq(read_before_key.string_length("file_path"), Some(2))
  let read_mid_string = @util.PartialArguments::new()
  append_quietly(read_mid_string, "{\"file_path\":\"a")
  assert_eq(read_mid_string.text("file_path"), Some("a"))
  assert_true(append_and_refresh(read_mid_string, "b\\q\"}"))
  assert_eq(read_mid_string.text("file_path"), Some("ab"))
  assert_eq(read_mid_string.string_length("file_path"), Some(2))
  assert_true(read_mid_string.invalid())
}

///|
test "returns the prefix before an invalid unicode escape, matching a read made before the failure (partial-json.spec.ts:662)" {
  let lazy_view = @util.PartialArguments::from_text(
    "{\"file_path\":\"ab\\u12G4\"}",
  )
  assert_false(lazy_view.invalid())
  assert_eq(lazy_view.text("file_path"), Some("ab"))
  assert_true(lazy_view.invalid())
  assert_eq(lazy_view.string_length("file_path"), Some(2))
  assert_false(lazy_view.complete("file_path"))
  let eager = @util.PartialArguments::new()
  assert_true(eager.text("file_path") is None)
  append_quietly(eager, "{\"file_path\":\"ab\\u12G4\"}")
  assert_false(eager.invalid())
  assert_eq(eager.text("file_path"), Some("ab"))
  assert_true(eager.invalid())
  assert_eq(eager.string_length("file_path"), Some(2))
}

///|
test "matches an escaped key against its decoded name (partial-json.spec.ts:681)" {
  let view = streamed(["{\"file\\u005fpath\":\"x\",\"a\\\"b\":\"v\"}"])
  assert_eq(view.keys(), ["file_path", "a\"b"])
  assert_eq(view.text("file_path"), Some("x"))
  assert_eq(view.text("a\"b"), Some("v"))
}

///|
test "accepts JSON whitespace around every structural token (partial-json.spec.ts:688)" {
  let view = streamed([
    " \n{\t\"file_path\"\r:\n\"x\"\t,\r\"content\" : \"y\" ,\n\"n\" : 1 ,\t\"o\" : { \"k\" : [ 1 ] } \n}\r\n",
  ])
  assert_eq(view.keys(), ["file_path", "content", "n", "o"])
  assert_eq(view.text("file_path"), Some("x"))
  assert_eq(view.text("content"), Some("y"))
  assert_true(view.value("n") == Some(Json::number(1)))
  assert_true(
    view.value("o") ==
    Some(Json::object({ "k": Json::array([Json::number(1)]) })),
  )
  assert_false(view.invalid())
}

///|
test "accepts an empty object and trailing whitespace after the close, but nothing else after it (partial-json.spec.ts:698)" {
  for text in ["{}", "{ \n}", "{\"a\":1} \n\t\r", ""] {
    let view = @util.PartialArguments::from_text(text)
    assert_false(view.invalid())
    assert_false(view.has("b"))
  }
  assert_true(@util.PartialArguments::from_text("{} x").invalid())
  let doubled = @util.PartialArguments::from_text("{\"file_path\":\"x\"}}")
  assert_true(doubled.invalid())
  assert_eq(doubled.text("file_path"), Some("x"))
}

///|
test "reports a streaming object closed when its outer closing brace arrives (partial-json.spec.ts:709)" {
  let view = @util.PartialArguments::new()
  assert_false(view.closed())
  append_quietly(view, "{\"a\":1,\"b\":\"x")
  assert_false(view.closed())
  append_quietly(view, "\"}")
  assert_true(view.closed())
  append_quietly(view, " \n")
  assert_true(view.closed())
  assert_false(view.invalid())
  assert_true(streamed(["{}"]).closed())
  let broken = @util.PartialArguments::new()
  append_quietly(broken, "{\"a\":tru")
  assert_false(broken.closed())
  append_quietly(broken, "}")
  assert_true(broken.closed())
  assert_false(broken.invalid())
  assert_true(broken.value("a") is None)
  assert_true(broken.invalid())
}

///|
test "lets a repeated key replace the earlier entry without repeating the key (partial-json.spec.ts:731)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"file_path\":\"a\",")
  assert_eq(view.text("file_path"), Some("a"))
  append_quietly(view, "\"file_path\":\"")
  assert_eq(view.keys(), ["file_path"])
  assert_eq(view.text("file_path"), Some(""))
  assert_false(view.complete("file_path"))
  append_quietly(view, "bc\",")
  assert_eq(view.text("file_path"), Some("bc"))
  append_quietly(view, "\"file_path\":[1],")
  assert_true(view.value("file_path") == Some(Json::array([Json::number(1)])))
  assert_true(view.text("file_path") is None)
  assert_true(view.string_length("file_path") is None)
  append_quietly(view, "\"file_path\":\"d\"}")
  assert_eq(view.text("file_path"), Some("d"))
  assert_true(view.value("file_path") is None)
  assert_eq(view.keys(), ["file_path"])
  assert_false(view.invalid())
}

///|
fn check_fragmentation(text : String) -> Unit raise {
  let expected = snapshot_of(@util.PartialArguments::from_text(text))
  let chunkings : Array[Array[String]] = [slices(text, fn() { 1 })]
  for seed in 1..<=8 {
    chunkings.push(slices(text, seeded_sizes(seed)))
  }
  for chunks in chunkings {
    let eager = @util.PartialArguments::new()
    let _ = snapshot_of_keys(eager, expected.keys)
    for chunk in chunks {
      let _ = append_and_refresh(eager, chunk)
    }
    assert_true(snapshot_of_keys(eager, expected.keys) == expected)
    assert_true(snapshot_of(streamed(chunks)) == expected)
  }
}

///|
test "answers the same whether scanned eagerly per character, per seeded 1-3 character slice, or lazily as a whole (partial-json.spec.ts:757)" {
  for text in closed_texts {
    check_fragmentation(text)
  }
  for text in invalid_texts {
    check_fragmentation(text)
  }
}

///|
fn check_every_cut(text : String) -> Unit raise {
  let expected = snapshot_of(@util.PartialArguments::from_text(text))
  for cut in 0..<=text.length() {
    let view = @util.PartialArguments::new()
    append_quietly(view, unit_slice(text, 0, cut))
    let midway = snapshot_of_keys(view, expected.keys)
    for pair in midway.fields {
      let field = pair.1
      match field.text {
        Some(text) => {
          let prefix_length = if text.length() < 4 { text.length() } else { 4 }
          assert_eq(field.length, Some(text.length()))
          assert_eq(field.prefix, Some(unit_slice(text, 0, prefix_length)))
          assert_eq(field.exceeds, text.length() > 4)
        }
        None => ()
      }
    }
    append_quietly(view, unit_slice(text, cut, text.length()))
    assert_true(snapshot_of_keys(view, expected.keys) == expected)
  }
}

///|
test "keeps text and length consistent when the first read lands at any character boundary (partial-json.spec.ts:771)" {
  for text in closed_texts {
    check_every_cut(text)
  }
  for text in invalid_texts {
    check_every_cut(text)
  }
}

///|
test "publishes a completion error discovered by a later content read during sealed refresh (partial-json.spec.ts:792)" {
  let view = streamed(["{\"a\":\"ab\""])
  assert_true(view.complete("a"))
  assert_eq(view.text("a"), Some("ab"))
  append_quietly(view, ",\"a\":\"ab\\q\"}")
  let _ = view.settle("{\"a\":\"ab\",\"a\":\"ab\\q\"}")
  assert_true(view.refresh())
  assert_false(view.complete("a"))
  assert_eq(view.text("a"), Some("ab"))
  assert_false(view.refresh())
}

///|
test "reports no change while nothing has been read, then answers fully on the first read (partial-json.spec.ts:804)" {
  let view = @util.PartialArguments::new()
  assert_false(append_and_refresh(view, "{\"file_path\":\"src/a.ts\",\"n\":1,"))
  assert_false(append_and_refresh(view, "\"todos\":[1]}"))
  assert_eq(view.keys(), ["file_path", "n", "todos"])
  assert_eq(view.text("file_path"), Some("src/a.ts"))
  assert_true(view.value("todos") == Some(Json::array([Json::number(1)])))
}

///|
test "reports a length read only when its rounded-up step moves (partial-json.spec.ts:813)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"content\":\"")
  assert_eq(
    view.string_length("content", options={ step: Some(1024), offset: None, }),
    Some(0),
  )
  assert_true(append_and_refresh(view, "a"))
  assert_false(append_and_refresh(view, "a".repeat(1022)))
  assert_false(append_and_refresh(view, "a"))
  assert_eq(
    view.string_length("content", options={ step: Some(1024), offset: None, }),
    Some(1024),
  )
  assert_true(append_and_refresh(view, "a"))
  assert_false(append_and_refresh(view, "a".repeat(1023)))
  assert_true(append_and_refresh(view, "a"))
  assert_eq(
    view.string_length("content", options={ step: Some(1024), offset: None, }),
    Some(2049),
  )
  assert_false(append_and_refresh(view, "\"}"))
}

///|
test "treats a missing, zero, or fractional step as its floor of at least one (partial-json.spec.ts:828)" {
  let per_character = @util.PartialArguments::new()
  append_quietly(per_character, "{\"c\":\"")
  let _ = per_character.string_length("c")
  let _ = per_character.string_length("c", options=LengthReadOptions::{
    step: None,
    offset: None,
  })
  let _ = per_character.string_length("c", options={
    step: Some(0),
    offset: None,
  })
  let text = "abc"
  for i in 0..<text.length() {
    assert_true(append_and_refresh(per_character, text[i:i + 1].to_owned()))
  }
  let by_two = @util.PartialArguments::new()
  append_quietly(by_two, "{\"c\":\"")
  // The spec's `{ step: 2.9 }` exercises Math.floor; options are `Int` here,
  // so the floored 2 is passed directly (declared in the file header).
  let _ = by_two.string_length("c", options={ step: Some(2), offset: None, })
  assert_true(append_and_refresh(by_two, "a"))
  assert_false(append_and_refresh(by_two, "b"))
  assert_true(append_and_refresh(by_two, "c"))
  assert_false(append_and_refresh(by_two, "d"))
}

///|
test "reports a text read on every decoded character and nothing else (partial-json.spec.ts:845)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"description\":\"")
  assert_eq(view.text("description"), Some(""))
  let text = "hello"
  for i in 0..<text.length() {
    assert_true(append_and_refresh(view, text[i:i + 1].to_owned()))
  }
  assert_false(append_and_refresh(view, "\\"))
  assert_true(append_and_refresh(view, "n"))
  assert_false(append_and_refresh(view, "\""))
  assert_false(append_and_refresh(view, ",\"n\":1}"))
  assert_eq(view.text("description"), Some("hello\n"))
}

///|
test "stops reporting a bounded text prefix after its decoded limit (partial-json.spec.ts:857)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"command\":\"")
  assert_eq(view.text_prefix("command", 4), Some(""))
  assert_true(append_and_refresh(view, "ab"))
  assert_true(append_and_refresh(view, "cd"))
  assert_eq(view.text_prefix("command", 4), Some("abcd"))
  assert_false(append_and_refresh(view, "ef"))
  assert_eq(view.text_prefix("command", 4), Some("abcd"))
  assert_true(view.string_exceeds("command", 4))
  assert_eq(view.text("command"), Some("abcdef"))
}

///|
test "evaluates deferred fragments together at the publication point (partial-json.spec.ts:870)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"content\":\"")
  assert_eq(
    view.string_length("content", options={ step: Some(4), offset: None, }),
    Some(0),
  )
  append_quietly(view, "ab")
  append_quietly(view, "cd")
  assert_true(view.refresh())
  assert_eq(
    view.string_length("content", options={ step: Some(4), offset: None, }),
    Some(4),
  )
  assert_false(view.refresh())
  append_quietly(view, "ef")
  assert_true(view.refresh())
  append_quietly(view, "gh")
  assert_false(view.refresh())
  assert_eq(
    view.string_length("content", options={ step: Some(4), offset: None, }),
    Some(8),
  )
}

///|
test "bounds decoded prefixes across JSON escapes and parsed objects (partial-json.spec.ts:886)" {
  assert_eq(
    @util.PartialArguments::from_text("{\"command\":\"\\u4e2d tail\"}").text_prefix(
      "command", 1,
    ),
    Some("中"),
  )
  assert_true(@util.PartialArguments::empty().text_prefix("missing", 4) is None)
  assert_eq(
    @util.PartialArguments::from_text("{\"command\":\"a\\n\\u4e2d😀z\"}").text_prefix(
      "command", 4,
    ),
    Some("a\n中" + lone_surrogate(0xd83d)),
  )
  let from_object = @util.PartialArguments::from_object(
    Json::object({ "command": Json::string("abcdef") }),
  )
  assert_eq(from_object.text_prefix("command", 3), Some("abc"))
  assert_true(from_object.string_exceeds("command", 3))
  assert_false(from_object.string_exceeds("command", 6))
  let not_string = @util.PartialArguments::from_object(
    Json::object({ "command": Json::number(1) }),
  )
  assert_true(not_string.text_prefix("command", 3) is None)
  assert_false(not_string.string_exceeds("command", 3))
}

///|
test "tracks bounded reads through split Unicode escapes and repeated fields (partial-json.spec.ts:897)" {
  let view = @util.PartialArguments::new()
  let observe = fn() -> (String?, Bool) {
    (view.text_prefix("command", 1), view.string_exceeds("command", 1))
  }
  assert_eq(observe(), (None, false))
  let steps : Array[(String, String?, Bool, Bool)] = [
    ("{\"command\":\"\\ud83", Some(""), false, true),
    ("d", Some(lone_surrogate(0xd83d)), false, true),
    ("\\ude", Some(lone_surrogate(0xd83d)), false, false),
    ("00", Some(lone_surrogate(0xd83d)), true, true),
    ("x\"", Some(lone_surrogate(0xd83d)), true, false),
    (",\"command\":\"", Some(""), false, true),
    ("\\u4e", Some(""), false, false),
    ("2d", Some("中"), false, true),
    ("x\"", Some("中"), true, true),
    (",\"command\":0}", None, false, true),
  ]
  for step in steps {
    let (fragment, prefix, exceeds, changed) = step
    append_quietly(view, fragment)
    assert_eq(observe(), (prefix, exceeds))
    assert_eq(view.refresh(), changed)
    assert_false(view.refresh())
  }
}

///|
test "reports a has read when the field begins: at a string quote or the first character of another value (partial-json.spec.ts:920)" {
  let view = @util.PartialArguments::new()
  assert_false(view.has("x"))
  assert_false(view.has("y"))
  assert_false(append_and_refresh(view, "{\"a\":1,\"x\""))
  assert_false(append_and_refresh(view, ":"))
  assert_true(append_and_refresh(view, "\""))
  assert_false(append_and_refresh(view, "v\",\"y\":"))
  assert_true(append_and_refresh(view, "1"))
  assert_false(append_and_refresh(view, "}"))
}

///|
test "reports a complete read when the string closes or the value lands (partial-json.spec.ts:932)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"file_path\":\"a")
  assert_false(view.complete("file_path"))
  assert_false(view.complete("todos"))
  assert_false(append_and_refresh(view, "b"))
  assert_true(append_and_refresh(view, "\""))
  assert_false(append_and_refresh(view, ",\"todos\":[1,"))
  assert_true(append_and_refresh(view, "2]"))
  assert_false(append_and_refresh(view, "}"))
}

///|
test "reports a value read only when the value lands, not while its nested text streams (partial-json.spec.ts:944)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"todos\":")
  assert_true(view.value("todos") is None)
  assert_false(append_and_refresh(view, "[{\"content\":\"x\""))
  assert_false(append_and_refresh(view, "}"))
  assert_true(append_and_refresh(view, "]"))
  assert_true(
    view.value("todos") ==
    Some(Json::array([Json::object({ "content": Json::string("x") })])),
  )
  assert_false(append_and_refresh(view, "}"))
}

///|
test "reports empty keys and new keys, not repeated keys (partial-json.spec.ts:955)" {
  let view = @util.PartialArguments::new()
  assert_eq(view.keys(), [])
  assert_true(append_and_refresh(view, "{\"\":\"x\""))
  assert_false(append_and_refresh(view, ",\"\":\"y\""))
  assert_false(append_and_refresh(view, ",\"b\""))
  assert_true(append_and_refresh(view, ":1"))
  assert_eq(view.keys(), ["", "b"])
}

///|
test "reports a closed read when the outer object closes or indexing fails (partial-json.spec.ts:965)" {
  let view = @util.PartialArguments::new()
  assert_false(view.closed())
  assert_false(append_and_refresh(view, "{\"a\":1,\"b\":\"x\""))
  assert_true(append_and_refresh(view, "}"))
  assert_false(append_and_refresh(view, " "))
  let broken = @util.PartialArguments::new()
  assert_false(broken.closed())
  assert_false(append_and_refresh(broken, "{\"a\":"))
  assert_true(append_and_refresh(broken, "]"))
  assert_true(broken.closed())
  assert_true(broken.invalid())
  assert_false(append_and_refresh(broken, "}"))
}

///|
test "keeps an observed text change pending until refresh (partial-json.spec.ts:981)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"a\":\"")
  assert_eq(view.text("a"), Some(""))
  append_quietly(view, "xy")
  assert_eq(view.text("a"), Some("xy"))
  assert_true(view.refresh())
  assert_false(view.refresh())
  append_quietly(view, "z")
  assert_eq(view.text("a"), Some("xyz"))
  assert_true(view.refresh())
  assert_false(view.refresh())
}

///|
test "keeps changes pending while several readers inspect the same field (partial-json.spec.ts:995)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"command\":\"ab")
  let observe = fn() -> (String?, String?, Bool) {
    (
      view.text("command"),
      view.text_prefix("command", 3),
      view.string_exceeds("command", 3),
    )
  }
  assert_eq(observe(), (Some("ab"), Some("ab"), false))
  append_quietly(view, "cd")
  assert_eq(observe(), (Some("abcd"), Some("abc"), true))
  assert_eq(
    view.string_length("command", options={ step: Some(4), offset: None, }),
    Some(4),
  )
  assert_true(view.refresh())
  assert_false(view.refresh())
  append_quietly(view, "e")
  assert_eq(observe(), (Some("abcde"), Some("abc"), true))
  assert_eq(
    view.string_length("command", options={ step: Some(4), offset: None, }),
    Some(5),
  )
  assert_true(view.refresh())
  assert_false(view.refresh())
}

///|
test "keeps length observations independent by step and offset until refresh (partial-json.spec.ts:1016)" {
  let view = @util.PartialArguments::new()
  append_quietly(view, "{\"content\":\"a")
  let observe = fn() -> (Int?, Int?, Int?) {
    (
      view.string_length("content", options={ step: Some(4), offset: None, }),
      view.string_length("content", options={ step: Some(4), offset: Some(2), }),
      view.string_length("content", options={ step: Some(8), offset: None, }),
    )
  }
  assert_eq(observe(), (Some(1), Some(1), Some(1)))
  let steps : Array[(String, Int, Bool)] = [
    ("b", 2, false),
    ("c", 3, true),
    ("d", 4, false),
    ("e", 5, true),
    ("fgh", 8, true),
    ("i", 9, true),
  ]
  for step in steps {
    let (fragment, length, changed) = step
    append_quietly(view, fragment)
    assert_eq(observe(), (Some(length), Some(length), Some(length)))
    assert_eq(view.refresh(), changed)
    assert_false(view.refresh())
  }
}

///|
test "ignores text after structural failure and retains an invalid string prefix (partial-json.spec.ts:1040)" {
  let view = @util.PartialArguments::new()
  assert_false(view.has("file_path"))
  assert_false(append_and_refresh(view, "{\"n\":1,\"b\":}"))
  assert_true(view.invalid())
  assert_true(view.value("n") == Some(Json::number(1)))
  assert_false(append_and_refresh(view, ",\"file_path\":\"x\"}"))
  assert_false(view.has("file_path"))
  assert_true(view.invalid())
  let mid_string = @util.PartialArguments::new()
  append_quietly(mid_string, "{\"file_path\":\"ab")
  assert_eq(mid_string.text("file_path"), Some("ab"))
  assert_false(append_and_refresh(mid_string, "\\q\"}"))
  assert_true(mid_string.invalid())
  assert_eq(mid_string.text("file_path"), Some("ab"))
  assert_eq(mid_string.string_length("file_path"), Some(2))
  assert_false(mid_string.complete("file_path"))
}

///|
test "tracks a write call streamed in 3-character slices exactly as an independent oracle predicts (partial-json.spec.ts:1060)" {
  let content = [
    "import { a } from \"./a.ts\"", "", "export const x = `${a}\\n`\t// \"quoted\" and C:\\path",
    "bell \u{7} 中文 😀", "",
  ].join("\n")
  let text = Json::object({
    "file_path": Json::string("src/a.ts"),
    "content": Json::string(content),
    "overwrite": Json::boolean(true),
  }).stringify()
  assert_true(text.contains("\\u0007"))
  let view = @util.PartialArguments::new()
  let observe = fn() -> (String?, Bool, Int?, Int?, Json?) {
    let length = view.string_length("content", options={
      step: Some(64),
      offset: None,
    })
    (
      view.text("file_path"),
      view.complete("file_path"),
      length,
      match length {
        None => None
        Some(value) => Some((value + 63) / 64)
      },
      view.value("overwrite"),
    )
  }
  let mut before = observe()
  assert_eq(before, (None, false, None, None, None))
  let chunks = slices(text, fn() { 3 })
  let mut reported = 0
  let mut previous_length = 0
  for chunk in chunks {
    append_quietly(view, chunk)
    let changed = view.refresh()
    let after = observe()
    // Source: `partial-json.spec.ts:1095-1098` — the oracle compares the
    // displayed answers (path, pathDone, steps, overwrite); the raw length is
    // displayed but deliberately not part of the change prediction.
    let expect_changed = after.0 != before.0 ||
      after.1 != before.1 ||
      after.3 != before.3 ||
      after.4 != before.4
    assert_eq(changed, expect_changed)
    if changed {
      reported += 1
    }
    match after.2 {
      None => ()
      Some(length) => {
        assert_true(after.1)
        assert_true(length >= previous_length)
        previous_length = length
      }
    }
    before = after
  }
  let content_length = content.length()
  assert_true(reported > 0)
  assert_true(reported < chunks.length() / 2)
  assert_eq(
    before,
    (
      Some("src/a.ts"),
      true,
      Some(content_length),
      Some((content_length + 63) / 64),
      Some(Json::boolean(true)),
    ),
  )
  assert_true(view.complete("content"))
  assert_eq(view.keys(), ["file_path", "content", "overwrite"])
  assert_false(view.invalid())
}

///|
test "freezes as invalid on malformed input and ignores later text (partial-json.spec.ts:1131)" {
  let cases : Array[(String, String)] = [
    ("x", "a first character other than {"),
    ("{1", "a key that is not a string"),
    ("{\"a\":1,}", "a trailing comma before the closing brace"),
    ("{\"a\":1, 2", "a key that is not a string after a comma"),
    ("{\"a\\q\":1}", "a key with an invalid escape"),
    ("{\"a\" 1", "a missing colon"),
    ("{\"a\":}", "a value starting with }"),
    ("{\"a\":,", "a value starting with ,"),
    ("{\"a\"::", "a value starting with :"),
    ("{\"a\":]", "a value starting with ]"),
    ("{\"a\":\"b\" x", "text other than , or } after a value"),
    ("{\"file_path\":\"x\"}}", "a second closing brace"),
    ("{\"a\":[}", "mismatched nested brackets"),
    ("{\"a\":{\"b\":[]]", "mismatched nested object brackets"),
    ("{\"a\\u12G4\":1}", "a non-hex digit in a key escape"),
    ("{\"a\nb\":1}", "an unescaped control character in a key"),
  ]
  for case_ in cases {
    let (text, label) = case_
    assert_true(@util.PartialArguments::from_text(text).invalid())
    let view = @util.PartialArguments::new()
    assert_false(view.has("later"))
    append_quietly(view, text)
    assert_true(view.invalid())
    assert_true(view.closed())
    assert_false(append_and_refresh(view, ",\"later\":\"x\"}"))
    assert_false(view.has("later"))
    ignore(label)
  }
}

///|
test "indexes later keys before validating the malformed value (partial-json.spec.ts:1152)" {
  let cases : Array[(String, String, String?)] = [
    ("{\"file_path\":\"ab\\q\",\"later\":\"x\"}", "file_path", Some("ab")),
    ("{\"file_path\":\"ab\\u12G4\",\"later\":\"x\"}", "file_path", Some("ab")),
    ("{\"file_path\":\"ab\nc\",\"later\":\"x\"}", "file_path", Some("ab")),
    ("{\"a\":tru,\"later\":\"x\"}", "a", None),
    ("{\"a\":1.,\"later\":\"x\"}", "a", None),
    ("{\"a\":1. ,\"later\":\"x\"}", "a", None),
    ("{\"a\":[tru],\"later\":\"x\"}", "a", None),
    ("{\"a\":{\"b\":\"\\q\"},\"later\":\"x\"}", "a", None),
  ]
  for case_ in cases {
    let (text, key, prefix) = case_
    let view = @util.PartialArguments::from_text(text)
    assert_eq(view.keys(), [key, "later"])
    assert_true(view.has(key))
    assert_true(view.complete(key))
    assert_true(view.has("later"))
    assert_false(view.invalid())
    assert_eq(view.text("later"), Some("x"))
    assert_false(view.invalid())
    match prefix {
      None => assert_true(view.value(key) is None)
      Some(expected) => {
        assert_eq(view.text(key), Some(expected))
        assert_eq(view.string_length(key), Some(expected.length()))
      }
    }
    assert_true(view.invalid())
    assert_false(view.complete(key))
    assert_eq(view.text("later"), Some("x"))
  }
}

///|
test "keeps the outer object open after reading invalid contents (partial-json.spec.ts:1175)" {
  let cases : Array[(String, String?)] = [
    ("{\"bad\":\"ab\\q\",", Some("ab")),
    ("{\"bad\":[tru],", None),
  ]
  for case_ in cases {
    let (head, prefix) = case_
    let view = streamed([head])
    assert_false(view.closed())
    assert_false(view.has("later"))
    assert_false(view.invalid())
    match prefix {
      None => assert_true(view.value("bad") is None)
      Some(expected) => assert_eq(view.text("bad"), Some(expected))
    }
    assert_true(view.invalid())
    assert_false(view.closed())
    assert_false(view.refresh())
    append_quietly(view, "\"later\":\"ok\"")
    assert_true(view.refresh())
    assert_eq(view.keys(), ["bad", "later"])
    assert_eq(view.text("later"), Some("ok"))
    assert_true(view.invalid())
    assert_false(view.closed())
    append_quietly(view, "}")
    assert_true(view.refresh())
    assert_true(view.closed())
    assert_false(view.refresh())
  }
}

///|
test "rejects an incomplete Unicode escape when its closed string is first read (partial-json.spec.ts:1198)" {
  let view = @util.PartialArguments::from_text("{\"a\":\"\\u12\"}")
  assert_true(view.complete("a"))
  assert_false(view.invalid())
  assert_eq(view.text("a"), Some(""))
  assert_true(view.invalid())
  assert_false(view.complete("a"))
}

///|
test "indexes past a nested unescaped newline and reports it when the container is read (partial-json.spec.ts:1207)" {
  let view = @util.PartialArguments::from_text(
    "{\"a\":{\"b\":\"x\ny\"},\"later\":1}",
  )
  assert_eq(view.keys(), ["a", "later"])
  assert_true(view.complete("a"))
  assert_false(view.invalid())
  assert_true(view.value("a") is None)
  assert_true(view.invalid())
  assert_false(view.complete("a"))
  assert_true(view.value("later") == Some(Json::number(1)))
}

///|
test "discovers malformed escapes from a length-only read (partial-json.spec.ts:1218)" {
  let view = @util.PartialArguments::from_text(
    "{\"content\":\"ab\\q\",\"later\":1}",
  )
  assert_true(view.complete("content"))
  assert_false(view.invalid())
  assert_eq(view.string_length("content"), Some(2))
  assert_true(view.invalid())
  assert_false(view.complete("content"))
  assert_true(view.value("later") == Some(Json::number(1)))
}

///|
test "caches a malformed container result without parsing unrelated containers (partial-json.spec.ts:1228)" {
  // The spec counts JSON.parse calls with a spy; the same facts are asserted
  // here through the readers' answers alone.
  let view = @util.PartialArguments::from_text("{\"bad\":[tru],\"good\":[1]}")
  assert_eq(view.keys(), ["bad", "good"])
  assert_true(view.has("bad"))
  assert_true(view.complete("bad"))
  assert_true(view.complete("good"))
  assert_false(view.invalid())
  assert_true(view.value("bad") is None)
  assert_true(view.value("bad") is None)
  assert_false(view.complete("bad"))
  assert_true(view.invalid())
  let good = view.value("good")
  assert_true(good == Some(Json::array([Json::number(1)])))
  assert_true(view.value("good") == good)
}

///|
test "stops at the first invalid character of a fragment and ignores the rest of it (partial-json.spec.ts:1253)" {
  let view = @util.PartialArguments::from_text("{\"a\" 1,\"file_path\":\"x\"}")
  assert_true(view.invalid())
  assert_eq(view.keys(), [])
  assert_false(view.has("file_path"))
}

///|
/// DOD-35/A9 acceptance: 10k characters streamed one piece at a time, with a
/// read after every append, stay inside a wall-clock budget. Every reader used
/// here is cached and incremental, so a correct view makes one pass over the
/// text; a reader that rescanned from the start would make ~50M character
/// steps. The budget is ~50x the ~20 ms this takes on the reference machine,
/// so machine noise cannot trip it — only a complexity regression can.
test "streams 10000 characters in pieces inside the performance guard (DOD-35 A9)" {
  let content = String::make(10_000, 'a')
  let view = @util.PartialArguments::new()
  view.append("{\"data\":\"")
  let started = @env.now()
  for i in 0..<10_000 {
    view.append("a")
    // Read after every append so the incremental caches, not only the final
    // scan, are what the budget measures.
    assert_eq(view.string_length("data"), Some(i + 1))
    let shown = if i + 1 < 4 { i + 1 } else { 4 }
    assert_eq(view.text_prefix("data", 4), Some(String::make(shown, 'a')))
    assert_eq(view.string_exceeds("data", 8), i + 1 > 8)
    assert_true(view.has("data"))
  }
  let elapsed = @env.now() - started
  assert_true(elapsed < 1_000)
  assert_eq(view.string_length("data"), Some(10_000))
  assert_eq(view.text("data"), Some(content))
}
