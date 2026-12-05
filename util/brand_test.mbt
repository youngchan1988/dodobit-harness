// Blackbox tests for the nominal-primitive helpers.
//
// `brand.spec.ts` only exercises the numeric half; the string half cites the
// function semantics in `packages/util/brand/src/index.ts`.

///|
enum OrdinalTag {
  OrdinalTag
} derive(Eq, Debug)

///|
enum NameTag {
  NameTag
} derive(Eq, Debug)

///|
test "brands a number without changing its runtime value (brand.spec.ts:7)" {
  let value : @util.BrandedNumber[OrdinalTag] = @util.brand_number(
    7,
    OrdinalTag,
  )
  assert_eq(value.value, 7)
  assert_true(value == @util.brand_number(7, OrdinalTag))
}

///|
test "brands a string without changing its runtime value (index.ts:28 brandString)" {
  let value : @util.Branded[NameTag] = @util.brand_string("session-1", NameTag)
  assert_eq(value.value, "session-1")
  assert_true(value == @util.brand_string("session-1", NameTag))
}

///|
test "keeps two brands over the same payload apart (index.ts:18 Branded)" {
  // The brands are distinct types, so the payload alone does not make two
  // branded values equal: each is only comparable with its own brand.
  let ordinal = @util.brand_number(1, OrdinalTag)
  let other = @util.brand_number(1, OrdinalTag)
  assert_true(ordinal == other)
  assert_false(ordinal == @util.brand_number(2, OrdinalTag))
  let name = @util.brand_string("1", NameTag)
  assert_eq(name.value, "1")
}

///|
test "renders the payload through Debug (index.ts:18 Branded)" {
  let value = @util.brand_string("session-1", NameTag)
  assert_true(
    @debug.Debug::to_repr(value).to_string().contains("session-1"),
  )
}

///|
test "keys a map by a branded value (index.ts:18 Branded)" {
  // The session stage added `Hash` to both wrappers: the TS brands key maps
  // directly (`ReadonlyMap<SessionSeq, Message>`), so a brand that cannot key
  // one is incomplete. The zero-size tag stays out, so two brands over the same
  // payload hash alike.
  let by_name : Map[@util.Branded[NameTag], Int] = Map([])
  by_name[@util.brand_string("session-1", NameTag)] = 1
  by_name[@util.brand_string("session-2", NameTag)] = 2
  assert_eq(by_name.get(@util.brand_string("session-1", NameTag)), Some(1))
  assert_eq(by_name.get(@util.brand_string("session-2", NameTag)), Some(2))
  assert_eq(by_name.get(@util.brand_string("absent", NameTag)), None)
  let by_ordinal : Map[@util.BrandedNumber[OrdinalTag], String] = Map([])
  by_ordinal[@util.brand_number(7, OrdinalTag)] = "seven"
  assert_eq(by_ordinal.get(@util.brand_number(7, OrdinalTag)), Some("seven"))
  assert_eq(by_ordinal.get(@util.brand_number(8, OrdinalTag)), None)
}
