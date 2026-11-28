// Adapter error type (sdk/CONTRACT.md §1): envelope `ok:false`, non-2xx
// responses and transport failures are all surfaced as `HarnessError`.

///|
/// The payload carried by every `HarnessError`.
pub(all) struct HarnessFailure {
  message : String
  status : Int?
  code : String?
} derive(Show, Eq)

///|
pub(all) suberror HarnessError {
  HarnessError(HarnessFailure)
}

///|
/// The payload of a raised `HarnessError`.
pub fn HarnessError::failure(self : HarnessError) -> HarnessFailure {
  match self {
    HarnessError(failure) => failure
  }
}

///|
/// Transport-level failure (connect refused, bridge error): no HTTP status.
pub fn HarnessError::transport(message : String) -> HarnessError {
  HarnessError({
    message: "transport error: \{message}",
    status: None,
    code: None,
  })
}
