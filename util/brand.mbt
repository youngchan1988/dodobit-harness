// Duplicate-install-safe nominal primitive helpers.
//
// Ported from deepseek-harness `packages/util/brand/src/index.ts` (39 lines).
//
// A brand makes structurally identical strings or numbers non-interchangeable
// at the type level: a session id cannot be passed where a tool-call id is
// expected, and an event sequence cannot be passed as a log offset. Comparison,
// logging, and serialization retain the underlying primitive behavior.
//
// Deviation from the TS source, and the reason this package is not four lines:
// `Branded<B>` there is a phantom type — `string & { readonly [BRAND]: B }` — so
// branding is erased entirely at runtime and costs nothing. MoonBit rejects an
// unused type parameter (`unused_type_variable`), so `B` cannot be carried
// invisibly; the port carries it in a real field holding a zero-size tag. The
// brand is therefore a genuine type-level distinction, at the price of one
// extra field and an explicit tag argument at the mint site. The tag is private
// so the only way to reach a `Branded[B]` from outside this package is the
// `brand_string` / `brand_number` cast, which is exactly the TS rule that only
// the domain owning a brand may mint one.
//
// Added by the session stage: `Hash` for both wrappers. The TS brands key maps
// directly (`ReadonlyMap<SessionSeq, Message>` in `core/session/src/surface.ts`),
// so a brand that cannot key one is incomplete; the impls hash the underlying
// primitive and let the zero-size tag stay out, which also keeps the `B : Hash`
// bound from spreading to every tag in every owning package.

///|
/// A string carrying the brand `B`.
///
/// Source: `index.ts:18` `Branded<B>`. The underlying string is the public
/// `value` field, so the comparison, logging, and serialization sites the TS
/// phantom type leaves unchanged read it directly.
pub(all) struct Branded[B] {
  /// The branded string; the same string the brand was applied to.
  value : String
  /// The zero-size tag that makes two brands distinct types. Private: a
  /// `Branded[B]` is minted by `brand_string`, never assembled field by field.
  priv marker : B
} derive(Eq, Debug)

///|
/// A number carrying the brand `B`.
///
/// Source: `index.ts:21` `BrandedNumber<B>`. The TS brand is over `number`;
/// the port brands MoonBit `Int`, which is the integer type the port's
/// sequence and offset vocabulary already uses.
pub(all) struct BrandedNumber[B] {
  /// The branded number; the same number the brand was applied to.
  value : Int
  /// The zero-size tag that makes two brands distinct types. Private for the
  /// same reason as `Branded::marker`.
  priv marker : B
} derive(Eq, Debug)

///|
/// Apply a compile-time string brand without changing the value.
///
/// Source: `index.ts:28` `brandString`. The TS function is an identity cast
/// whose brand is inferred from the return type; MoonBit needs the tag value to
/// build the wrapper, so the owning domain passes its own tag here rather than
/// letting callers name the brand.
pub fn[B] brand_string(value : String, marker : B) -> Branded[B] {
  { value, marker, }
}

///|
/// Apply a compile-time number brand without changing the value.
/// Source: `index.ts:37` `brandNumber`, with the same tag argument as
/// `brand_string`.
pub fn[B] brand_number(value : Int, marker : B) -> BrandedNumber[B] {
  { value, marker, }
}

///|
/// Two brands of the same string hash alike, and the zero-size tag does not
/// participate.
/// Source: `index.ts:18` `Branded<B>` — the TS phantom brand is erased, so the
/// branded string hashes exactly as the string does.
pub impl[B] Hash for Branded[B] with fn hash_combine(self, hasher) {
  hasher.combine_string(self.value)
}

///|
/// Two brands of the same number hash alike, for the same reason.
/// Source: `index.ts:21` `BrandedNumber<B>`.
pub impl[B] Hash for BrandedNumber[B] with fn hash_combine(self, hasher) {
  hasher.combine_int(self.value)
}
