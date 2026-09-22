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
  assert_true(value.to_repr().to_string().contains("session-1"))
}
