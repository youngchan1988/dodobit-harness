// Harness error base with a stable machine-routable code and chained cause.
// Package errors extend it so tool results and replay can retain failure class.
//
// Ported from deepseek-harness `packages/llm/llm/src/error.ts` (172 lines).
//
// Deviations from the TS source, all deliberate:
// - `HarnessError extends Error` becomes a `suberror` with a positional
//   payload `(message, code, cause)`. A MoonBit `suberror` is the type that can
//   be `raise`d and caught, which is what an `Error` subclass is for in TS; the
//   payload is positional because MoonBit rejects named fields in a suberror
//   variant. Read it by matching, as `error_chain` and `is_harness_error` do.
// - The TS class also carries `name`, set from `new.target.name` so a subclass
//   reports its own constructor name and an empty `message` renders as the
//   name instead of as nothing. MoonBit has no subclassing, so there is no name
//   to inherit: a failure with an empty message renders as an empty string.
// - `errorChain` takes `Error` rather than `unknown`. `unknown` is the type of
//   a JavaScript `catch` binding, which can hold anything; a MoonBit `raise` can
//   only carry an `Error`, so the branches that inspect a non-`Error` object for
//   a `message` property have no counterpart. Its `AggregateError` rendering and
//   its `Set`-based cycle guard go the same way: a MoonBit `Error` is immutable
//   and cannot contain itself, and there is no aggregate error type. A raised
//   value outside this module's vocabulary also has no message to read, so it
//   renders through `Error::to_string` — MoonBit's own form for the value.
// - The 0.2.3-alpha.2 sync's `LLM_FAILURE_CODES` / `RETRY_CODE_CHOICES` port
//   as the same ordered tables; TS's `satisfies` typing and the template
//   literal `HTTP_<number>` member become a runtime shape check in
//   `is_builtin_failure_code`. The `dsh-error` package move itself is a
//   layout change with no semantic counterpart: the port's `HarnessError`
//   already lives in this package.
// - `isContextWindowExceededError` and `isQuotaExceededError` are NOT ported.
//   Both are regular-expression classifiers over provider error text; neither
//   `moonbitlang/core` nor `moonbitlang/x` ships a regular-expression engine, and
//   the only callers are the adapter and retry-policy modules that this stage
//   excludes as the llm-streaming subsystem. Porting them means porting a
//   regular-expression engine first, so they belong with their callers; their
//   acceptance cases are `tests/service.spec.ts:105-135`.

///|
/// Base error for all harness failures.
///
/// Carries a `code` (stable, programmatic — e.g. `NO_ADAPTER`,
/// `INVALID_ARGS`) distinct from the human-readable message, and chains a
/// cause. Source: `error.ts:13` `HarnessError`. (`INVARIANT` left the
/// vocabulary with the removed runtime-invariants subsystem.)
pub suberror HarnessError {
  /// `(message, code, cause)` — route on the code, never by parsing the message.
  HarnessError(String, String, Error?)
}

///|
/// Build one harness failure.
///
/// Source: `error.ts:17` `new HarnessError(message, code, options)`. MoonBit
/// makes a `suberror` variant constructible only inside its own package, so this
/// is how a caller elsewhere mints one; `raise harness_error(...)` is the TS
/// `throw new HarnessError(...)`.
pub fn harness_error(
  message : String,
  code : String,
  cause? : Error,
) -> HarnessError {
  HarnessError(message, code, cause)
}

///|
/// Canonical provider-neutral code for a model request rejected because its
/// context window was exceeded. Source: `error.ts:25`
/// `CONTEXT_WINDOW_EXCEEDED_CODE`.
pub const CONTEXT_WINDOW_EXCEEDED_CODE : String = "CONTEXT_WINDOW_EXCEEDED"

///|
/// Canonical provider-neutral code for an exhausted account quota or balance.
/// Source: `error.ts:28` `QUOTA_EXCEEDED_CODE`.
pub const QUOTA_EXCEEDED_CODE : String = "QUOTA"

///|
/// Account-token quota that can be replenished through the first-party
/// billing page. Source: `error.ts:31` `ACCOUNT_QUOTA_EXCEEDED_CODE` (added
/// by the 0.2.1-rc.2 sync).
pub const ACCOUNT_QUOTA_EXCEEDED_CODE : String = "ACCOUNT_QUOTA"

///|
/// Canonical provider-neutral code for a response that completed normally but
/// carried no content blocks at all.
///
/// Providers occasionally emit a degenerate completion (a terminal stop with
/// zero output); adapters classify it as this failure instead of yielding an
/// empty assistant message, because an empty message silently ends the turn
/// with nothing for the user or the loop to act on. The attempt produced
/// nothing durable, so retry policy treats it as safe to repeat.
/// Source: `error.ts:39` `EMPTY_RESPONSE_CODE`.
pub const EMPTY_RESPONSE_CODE : String = "EMPTY_RESPONSE"

///|
/// Canonical provider-neutral code for a credential that was supplied but
/// cannot be used — malformed rather than absent.
///
/// Distinct from a missing credential because the fix differs: correct the
/// stored value rather than supply one. Deliberately outside the default
/// retryable set — a malformed credential fails identically on every attempt.
/// Source: `error.ts:48` `INVALID_CREDENTIAL_CODE`.
pub const INVALID_CREDENTIAL_CODE : String = "INVALID_CREDENTIAL"

///|
/// Canonical code for a request an image-capable route cannot send until more
/// of its images are offloaded.
///
/// The failure's `offload_images` names how many more of the oldest retained
/// occurrences must be offloaded before the agent or summarizer retries with
/// freshly derived input. Source: `error.ts:172` `IMAGE_OFFLOAD_REQUIRED_CODE`.
pub const IMAGE_OFFLOAD_REQUIRED_CODE : String = "IMAGE_OFFLOAD_REQUIRED"

///|
/// One built-in failure code and whether a provider retry policy may offer it
/// as a retry choice. Being a choice does not make a code retried by default.
pub(all) struct LlmFailureCodeInfo {
  code : String
  retry_choice : Bool
} derive(Eq, Debug)

///|
/// Keep the derived comparisons off the type's public method surface.
pub extend LlmFailureCodeInfo with Eq::{not_equal, equal}

///|
pub extend LlmFailureCodeInfo with @debug.Debug::{to_repr}

///|
/// Every failure code the built-in providers and the LLM runtime raise, in
/// definition order (alphabetical, as TS's object literal is).
/// Source: `error.ts` `LLM_FAILURE_CODES` (added by the 0.2.3-alpha.2 sync).
/// The TS type also admits an unclassified provider status as `HTTP_<number>`;
/// the port checks that shape in `is_builtin_failure_code` because MoonBit has
/// no template-literal type. Private because the table is mutable state; the
/// public accessor returns a copy.
let failure_codes : Array[LlmFailureCodeInfo] = [
  { code: "ABORTED", retry_choice: false, },
  { code: "ACCOUNT_QUOTA", retry_choice: false, },
  { code: "ACCOUNT_SIGN_IN_REQUIRED", retry_choice: false, },
  { code: "ACCOUNT_TOKEN_INVALID", retry_choice: false, },
  { code: "AUTH", retry_choice: false, },
  { code: "CLIENT_UPGRADE_REQUIRED", retry_choice: false, },
  { code: "CONTENT_REFUSED", retry_choice: false, },
  { code: "CONTEXT_WINDOW_EXCEEDED", retry_choice: false, },
  { code: "DISCOVERY_FAILED", retry_choice: false, },
  { code: "DISCOVERY_UNSUPPORTED", retry_choice: false, },
  { code: "DUPLICATE_ADAPTER", retry_choice: false, },
  { code: "DUPLICATE_DIRECTORY", retry_choice: false, },
  { code: "DUPLICATE_DISCOVERY", retry_choice: false, },
  { code: "EMPTY_RESPONSE", retry_choice: true, },
  { code: "FILES_API", retry_choice: false, },
  { code: "IMAGE_OFFLOAD_REQUIRED", retry_choice: false, },
  { code: "INVALID_ADAPTER", retry_choice: false, },
  { code: "INVALID_CATALOG", retry_choice: false, },
  { code: "INVALID_CONFIG", retry_choice: false, },
  { code: "INVALID_CREDENTIAL", retry_choice: false, },
  { code: "INVALID_DIRECTORY", retry_choice: false, },
  { code: "INVALID_DISCOVERY", retry_choice: false, },
  { code: "INVALID_MODEL_CONTEXT", retry_choice: false, },
  { code: "INVALID_MODEL_INFO", retry_choice: false, },
  { code: "INVALID_MODEL_MAX_TOKENS", retry_choice: false, },
  { code: "INVALID_MODEL_REASONING", retry_choice: false, },
  { code: "INVALID_PREPARED_CALL", retry_choice: false, },
  { code: "INVALID_REPLAY_STATE", retry_choice: false, },
  { code: "INVALID_REQUEST", retry_choice: false, },
  { code: "INVALID_RESPONSE", retry_choice: false, },
  { code: "MALFORMED_RESPONSE", retry_choice: true, },
  { code: "MISSING_CREDENTIAL", retry_choice: false, },
  { code: "MODEL_SWITCH_COMPACTION_FAILED", retry_choice: false, },
  { code: "MODEL_UNSUPPORTED", retry_choice: false, },
  { code: "NO_ADAPTER", retry_choice: false, },
  { code: "NO_CREDENTIAL_STORE", retry_choice: false, },
  { code: "NO_DISCOVERY", retry_choice: false, },
  { code: "PI_AI_ERROR", retry_choice: false, },
  { code: "QUOTA", retry_choice: true, },
  { code: "RATE_LIMIT", retry_choice: true, },
  { code: "REGISTRATION_DISPOSED", retry_choice: false, },
  { code: "REQUEST_EXTENSION", retry_choice: false, },
  { code: "REQUEST_HEADERS", retry_choice: false, },
  { code: "SERVER", retry_choice: true, },
  { code: "STREAM_CLOSED", retry_choice: true, },
  { code: "TIMEOUT", retry_choice: true, },
  { code: "TRANSPORT", retry_choice: true, },
  { code: "UNKNOWN", retry_choice: false, },
  { code: "UNKNOWN_MODEL", retry_choice: false, },
  { code: "UNSTORABLE_PROVIDER_ID", retry_choice: false, },
  { code: "UNSUPPORTED_CONTENT", retry_choice: false, },
  { code: "UNSUPPORTED_OPTION", retry_choice: false, },
  { code: "UNSUPPORTED_REASONING_EFFORT", retry_choice: false, },
]

///|
/// One copy of the built-in failure-code table in definition order.
/// Source: `error.ts` `LLM_FAILURE_CODES`.
pub fn builtin_failure_codes() -> Array[LlmFailureCodeInfo] {
  failure_codes.copy()
}

///|
/// The failure codes marked as retry-policy choices, in definition order.
/// Source: `error.ts` `RETRY_CODE_CHOICES`.
pub fn retry_code_choices() -> Array[String] {
  let choices : Array[String] = []
  for entry in failure_codes {
    if entry.retry_choice {
      choices.push(entry.code)
    }
  }
  choices
}

///|
/// Whether `code` is one of the built-in failure codes, or an unclassified
/// provider HTTP status written `HTTP_<number>`.
/// Source: `error.ts` `BuiltinLlmFailureCode`.
pub fn is_builtin_failure_code(code : String) -> Bool {
  if code.has_prefix("HTTP_") {
    let status = code[5:].to_owned()
    if status.length() > 0 {
      let mut digits = true
      for ch in status.iter() {
        if ch < '0' || ch > '9' {
          digits = false
          break
        }
      }
      if digits {
        return true
      }
    }
  }
  for entry in failure_codes {
    if entry.code == code {
      return true
    }
  }
  false
}

///|
/// Whether `code` may be offered as a provider retry-policy choice.
/// Source: `error.ts` `RETRY_CODE_CHOICES`.
pub fn is_retry_choice_code(code : String) -> Bool {
  for entry in failure_codes {
    if entry.code == code {
      return entry.retry_choice
    }
  }
  false
}

///|
/// Narrow an arbitrary raised value to a `HarnessError`.
///
/// Source: `error.ts:161` `isHarnessError`. The TS function is an `instanceof`
/// at a runtime boundary; the port matches the suberror, which is the same test
/// for the only value a `raise` can carry.
pub fn is_harness_error(value : Error) -> Bool {
  match value {
    HarnessError(_, _, _) => true
    _ => false
  }
}

///|
/// Render a raised value with its full cause chain, so a transport wrapper
/// surfaces the underlying failure instead of masking it.
///
/// Diagnostic-surface rendering only (messages, notices, logs) — never parse
/// the result; route on `HarnessError`'s code. Source: `error.ts:114`
/// `errorChain`: the outermost message first, each cause appended with `": "`,
/// skipped when it repeats the wrapper message verbatim.
pub fn error_chain(value : Error) -> String {
  match value {
    HarnessError(message, _, cause) => {
      let inner = match cause {
        Some(raised) => error_chain(raised)
        None => ""
      }
      // Wrappers like `HarnessError(String(value), code, { cause: value })`
      // repeat their cause verbatim; rendering it again would only add noise.
      if inner == "" || inner == message {
        message
      } else {
        "\{message}: \{inner}"
      }
    }
    // `Error::to_string` renders the constructor form (`Failure(plain failure)`),
    // which is the label this function's TS counterpart reads the message out
    // of. Take the message itself.
    Failure(message) => message
    _ => value.to_string()
  }
}
