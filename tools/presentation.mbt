// Tool render-intent vocabulary: the provider-neutral types a tool declares
// via `presentCall` / `presentResult` to say how one of its calls renders in a
// UI (an editor's tool-call card, a CLI log line).
//
// Ported from deepseek-harness `packages/core/tools/src/presentation.ts` (389
// lines): all 22 declared types, in source order, plus the presenter carriers
// `ToolDefinition` holds and the soft-validation rule `defineTool` applies to
// them (`schema.ts:600-612`).
//
// Deviations from the TS source, all deliberate:
//
// - **Union-with-a-`card`-tag becomes an enum.** TS discriminates
//   `ToolCallView` / `ToolResultView` (and the nested
//   `SearchResultView` / `WebResultView`) by a `card` / `kind` string field, so
//   a UI bridge `switch`es on the tag. MoonBit gets the same discrimination
//   from the enum constructor, which is what the tag existed for; `card()`,
//   `SearchResultView::shape` and `WebResultView::kind` are the tag readers,
//   for a bridge that wants the wire word rather than the constructor. Every
//   variant keeps its
//   own struct, so a reader that already switched to one arm reads its fields
//   exactly as TS reads them off the narrowed interface — the flattening TS's
//   structural typing gives is not reintroduced as an optional-field soup.
// - **`unknown` becomes `Json`.** `GenericCallView.rawInput` is `unknown` in
//   TS precisely because a caller may pass anything and the UI stringifies it.
//   The port's transport for "any value" is `Json`, and a presenter that wants
//   to hand a non-JSON value through is out of contract here (it would not
//   survive the session log the view is replayed from either).
// - **`ReadFileLine.number`, `SearchLineMatch.lineNumber`,
//   `WebFetchResultView.statusCode`, `ReadResultView.totalLines`** keep their TS
//   semantics but take the port's snake_case spelling; every wire name they
//   are serialized under is unchanged, because no stage of this port has added
//   a presentation codec (the same boundary `fixture.mbt` records for
//   `ContentBlock`).
// - **Presenters are fields, not methods.** TS attaches the two optional
//   methods to `ToolDefinition`; the port carries them as optional closures on
//   the same record (`types.mbt`), which is how every other tool callback is
//   carried. Their `(args: unknown)` parameter is `Json` for the same reason
//   as `rawInput`.
// - **`ToolResult.finalizeContent`'s result shell is absent.**
//   `presentResult` receives `{ content, isError, meta? }` — the durable result
//   projection — and that much needs nothing from the execution pipeline, so
//   it is declared here in full.
// - The two presenters return `None` rather than `undefined`, and the
//   soft-validation rule is the identical predicate `defineTool` already runs
//   for `isConcurrencySafe` (`schema.mbt`): validate first, fall back rather
//   than raise, because a UI replays arbitrary logged arguments.

///|
/// Category of a tool call, used by a UI to pick an icon or treatment. The
/// provider-neutral vocabulary lets tools describe themselves without depending
/// on a particular client; `Other` is the default.
/// Source: `presentation.ts:15` `ToolCallKind`.
pub(all) enum ToolCallKind {
  Read
  Edit
  Delete
  Move
  Search
  Execute
  Fetch
  Other
} derive(Eq, Debug)

///|
/// The wire word of one call kind.
/// Source: `presentation.ts:15` — the string-literal union members.
pub fn ToolCallKind::name(self : ToolCallKind) -> String {
  match self {
    Read => "read"
    Edit => "edit"
    Delete => "delete"
    Move => "move"
    Search => "search"
    Execute => "execute"
    Fetch => "fetch"
    Other => "other"
  }
}

///|
/// The call kind one wire word denotes, or `None` for a word outside the
/// vocabulary. Total, because a UI may read a kind off a foreign log entry.
/// Source: `presentation.ts:15`.
pub fn ToolCallKind::of_name(name : String) -> ToolCallKind? {
  match name {
    "read" => Some(Read)
    "edit" => Some(Edit)
    "delete" => Some(Delete)
    "move" => Some(Move)
    "search" => Some(Search)
    "execute" => Some(Execute)
    "fetch" => Some(Fetch)
    "other" => Some(Other)
    _ => None
  }
}

///|
/// A file location a tool reads or modifies, so a capable UI can "follow along"
/// — highlight or jump to the file (and line) as the tool runs.
/// Source: `presentation.ts:23` `FileLocation`.
pub(all) struct FileLocation {
  /// What the tool operated on (the model-facing path).
  path : String
  /// Optional 1-based line to focus (e.g. a read's offset).
  line : Int?
} derive(Eq, Debug)

///|
/// One file location.
/// Source: `presentation.ts:23`.
pub fn file_location(path : String, line? : Int) -> FileLocation {
  { path, line, }
}

///|
/// A single-file change a tool is about to make, for a UI that renders inline
/// diffs.
/// Source: `presentation.ts:34` `FileDiff`.
pub(all) struct FileDiff {
  path : String
  /// Prior content, or `None` for a new file / an overwrite (a call-time
  /// presenter has no access to the file's prior content).
  old_text : String?
  /// Content after the change.
  new_text : String
} derive(Eq, Debug)

///|
/// One file change.
/// Source: `presentation.ts:34`.
pub fn file_diff(
  path : String,
  old_text : String?,
  new_text : String,
) -> FileDiff {
  { path, old_text, new_text, }
}

///|
/// Provider-neutral pending-call presentation. Tools declare one tagged intent;
/// UI bridges map it without special-casing tool names.
/// Source: `presentation.ts:46` `ToolCallView`.
pub(all) enum ToolCallView {
  /// The default card: any tool whose call is not a terminal or a diff.
  Generic(GenericCallView)
  /// A call that IS a shell command running in a working directory.
  Terminal(TerminalCallView)
  /// A call that creates or modifies files, rendered as an inline diff card.
  Diff(DiffCallView)
} derive(Eq, Debug)

///|
/// The `card` tag of one pending-call view, as TS spells it on the wire.
/// Source: `presentation.ts:46` — the discriminant the union is tagged with.
pub fn ToolCallView::card(self : ToolCallView) -> String {
  match self {
    Generic(_) => "generic"
    Terminal(_) => "terminal"
    Diff(_) => "diff"
  }
}

///|
/// The default card: a titled tool-call row with an optional category icon, a
/// salient raw input, extra content blocks, and follow-along file locations.
/// Source: `presentation.ts:53` `GenericCallView`.
pub(all) struct GenericCallView {
  /// Human-readable, always-visible label describing what THIS call does.
  title : String
  /// Category for icon/treatment; absent means `other`.
  kind : ToolCallKind?
  /// The salient input to show in a detail/expanded view. NOT the full raw args
  /// object unless that is genuinely what a reader wants.
  raw_input : Json?
  /// UI-facing content blocks to show on the pending call alongside the title.
  content : Array[@llm.ContentBlock]?
  /// Files this call reads/modifies, for editor follow-along.
  locations : Array[FileLocation]?
} derive(Eq, Debug)

///|
/// A generic pending card.
/// Source: `presentation.ts:53`.
pub fn generic_call_view(
  title : String,
  kind? : ToolCallKind,
  raw_input? : Json,
  content? : Array[@llm.ContentBlock],
  locations? : Array[FileLocation],
) -> GenericCallView {
  { title, kind, raw_input, content, locations, }
}

///|
/// A call that IS a shell command running in a working directory: a capable UI
/// renders it as a terminal card (cwd-headed, with the command as the title and
/// live/afterward output from the `TerminalResultView`).
/// Source: `presentation.ts:84` `TerminalCallView`.
pub(all) struct TerminalCallView {
  /// The command, shown as the terminal card's title / header line.
  title : String
  /// A human-readable one-line summary of what the command does, rendered ABOVE
  /// the terminal card.
  description : String?
  /// Working directory the command runs in. An ABSOLUTE path is used as-is; a
  /// RELATIVE path is resolved by the UI bridge against the session workspace.
  cwd : String?
} derive(Eq, Debug)

///|
/// A terminal pending card.
/// Source: `presentation.ts:84`.
pub fn terminal_call_view(
  title : String,
  description? : String,
  cwd? : String,
) -> TerminalCallView {
  { title, description, cwd, }
}

///|
/// A call that creates or modifies files, rendered as an inline diff card by a
/// capable UI. The diffs are derived from the call ARGUMENTS (a create's
/// `oldText` is `None`); the tool emits a separate `DiffResultView` after
/// `execute`.
/// Source: `presentation.ts:110` `DiffCallView`.
pub(all) struct DiffCallView {
  /// Card header (e.g. `Write foo.txt`).
  title : String
  /// One entry per file the call changes.
  diffs : Array[FileDiff]
  /// Files this call modifies, for editor follow-along.
  locations : Array[FileLocation]?
} derive(Eq, Debug)

///|
/// A diff pending card.
/// Source: `presentation.ts:110`.
pub fn diff_call_view(
  title : String,
  diffs : Array[FileDiff],
  locations? : Array[FileLocation],
) -> DiffCallView {
  { title, diffs, locations, }
}

///|
/// One numbered line of a file, the unit a `ReadResultView` carries so a
/// capable UI can render a syntax-highlighted, line-numbered code view.
/// Source: `presentation.ts:127` `ReadFileLine`.
pub(all) struct ReadFileLine {
  /// The 1-based line number in the file (a window past `offset` keeps the
  /// file's own numbering, not a 1-based re-count).
  number : Int
  /// The line without its trailing newline, already truncated to the read
  /// tool's per-line cap.
  text : String
} derive(Eq, Debug)

///|
/// One returned read line.
/// Source: `presentation.ts:127`.
pub fn read_file_line(number : Int, text : String) -> ReadFileLine {
  { number, text, }
}

///|
/// How a tool wants the COMPLETED call shown — the *result* state, after
/// `execute` returns. A `card`-tagged union mirroring `ToolCallView`: a UI
/// switches on `card`.
/// Source: `presentation.ts:140` `ToolResultView`.
pub(all) enum ToolResultView {
  Generic(GenericResultView)
  Terminal(TerminalResultView)
  Diff(DiffResultView)
  Search(SearchResultView)
  Read(ReadResultView)
  Web(WebResultView)
} derive(Eq, Debug)

///|
/// The `card` tag of one completed view, as TS spells it on the wire.
/// Source: `presentation.ts:140`.
pub fn ToolResultView::card(self : ToolResultView) -> String {
  match self {
    Generic(_) => "generic"
    Terminal(_) => "terminal"
    Diff(_) => "diff"
    Search(_) => "search"
    Read(_) => "read"
    Web(_) => "web"
  }
}

///|
/// The default completed card: an optional replacement title and reformatted
/// content. An absent field keeps the pending title / renders the raw result
/// content.
/// Source: `presentation.ts:146` `GenericResultView`.
pub(all) struct GenericResultView {
  /// Replacement title for the completed call.
  title : String?
  /// UI-facing result content (harness `ContentBlock`s), reformatted from the
  /// model-facing result.
  content : Array[@llm.ContentBlock]?
} derive(Eq, Debug)

///|
/// A generic completed card.
/// Source: `presentation.ts:146`.
pub fn generic_result_view(
  title? : String,
  content? : Array[@llm.ContentBlock],
) -> GenericResultView {
  { title, content, }
}

///|
/// The completed state of a `TerminalCallView`: the captured output and exit
/// status.
/// Source: `presentation.ts:163` `TerminalResultView`.
pub(all) struct TerminalResultView {
  /// Replacement title for the completed call.
  title : String?
  /// Captured command output (stdout+stderr as the tool chooses to combine them).
  output : String?
  /// Process exit code, when the run ended by exiting (not a signal).
  exit_code : Int?
  /// Signal name that killed the process (e.g. `SIGTERM`). Mutually exclusive
  /// with `exitCode`.
  signal : String?
} derive(Eq, Debug)

///|
/// A terminal completed card.
/// Source: `presentation.ts:163`.
pub fn terminal_result_view(
  title? : String,
  output? : String,
  exit_code? : Int,
  signal? : String,
) -> TerminalResultView {
  { title, output, exit_code, signal, }
}

///|
/// A completed file mutation rendered as an inline diff card, the result-time
/// analogue of `DiffCallView`. Because a completed UI update replaces the
/// pending card content, mutation tools return this even when it repeats the
/// call-time diff.
/// Source: `presentation.ts:184` `DiffResultView`.
pub(all) struct DiffResultView {
  /// Replacement title for the completed call.
  title : String?
  /// The change to show, in file order — applied contextual hunks, or a
  /// whole-file diff when there is no before-image.
  diffs : Array[FileDiff]
} derive(Eq, Debug)

///|
/// A diff completed card.
/// Source: `presentation.ts:184`.
pub fn diff_result_view(
  title? : String,
  diffs~ : Array[FileDiff],
) -> DiffResultView {
  { title, diffs, }
}

///|
/// One matched line inside a `SearchFileMatches` group: its 1-based line number
/// and text.
/// Source: `presentation.ts:193` `SearchLineMatch`.
pub(all) struct SearchLineMatch {
  /// 1-based line number of the match within its file.
  line_number : Int
  /// The matched line text, as the tool surfaced it (the per-line preview
  /// budget already applied).
  line : String
} derive(Eq, Debug)

///|
/// One matched line.
/// Source: `presentation.ts:193`.
pub fn search_line_match(line_number : Int, line : String) -> SearchLineMatch {
  { line_number, line, }
}

///|
/// One file's grouped content matches for a `SearchMatchesResultView`, in
/// first-seen file order.
/// Source: `presentation.ts:201` `SearchFileMatches`.
pub(all) struct SearchFileMatches {
  /// The file the matches belong to (the model-facing display path).
  path : String
  /// The file's matched lines, in output order.
  matches : Array[SearchLineMatch]
} derive(Eq, Debug)

///|
/// One file's grouped matches.
/// Source: `presentation.ts:201`.
pub fn search_file_matches(
  path : String,
  matches : Array[SearchLineMatch],
) -> SearchFileMatches {
  { path, matches, }
}

///|
/// A completed content search (`grep`) rendered as a search card whose matches
/// are grouped by file. The discriminant is `shape`, not `kind`, so it never
/// collides with the `ToolCallKind` a bridge reads off a call view.
/// Source: `presentation.ts:216` `SearchMatchesResultView`.
pub(all) struct SearchMatchesResultView {
  /// Replacement title for the completed call.
  title : String?
  /// Matched lines grouped by file, in first-seen file order.
  files : Array[SearchFileMatches]
  /// Whether the tool capped the inline result.
  truncated : Bool
  /// Total matches the search found before capping.
  total : Int
} derive(Eq, Debug)

///|
/// A grouped-matches completed card.
/// Source: `presentation.ts:216`.
pub fn search_matches_result_view(
  title? : String,
  files~ : Array[SearchFileMatches],
  truncated~ : Bool,
  total~ : Int,
) -> SearchMatchesResultView {
  { title, files, truncated, total, }
}

///|
/// A completed path search (`glob`) rendered as a search card whose result is a
/// flat path list.
/// Source: `presentation.ts:235` `SearchPathsResultView`.
pub(all) struct SearchPathsResultView {
  /// Replacement title for the completed call.
  title : String?
  /// The discovered paths, in the tool's result order.
  paths : Array[String]
  /// Whether the tool capped the inline result.
  truncated : Bool
  /// Total paths the search found before capping.
  total : Int
} derive(Eq, Debug)

///|
/// A flat-path completed card.
/// Source: `presentation.ts:235`.
pub fn search_paths_result_view(
  title? : String,
  paths~ : Array[String],
  truncated~ : Bool,
  total~ : Int,
) -> SearchPathsResultView {
  { title, paths, truncated, total, }
}

///|
/// A completed search rendered as a search card. One `card: 'search'` view with
/// two `shape`-discriminated variants. The view carries no result text: a UI
/// without a search card falls back to the raw `tool/result` content. There is
/// no call-time analogue — a search call stays a `GenericCallView`
/// (`kind: 'search'`).
/// Source: `presentation.ts:258` `SearchResultView`.
pub(all) enum SearchResultView {
  Matches(SearchMatchesResultView)
  Paths(SearchPathsResultView)
} derive(Eq, Debug)

///|
/// The `shape` tag of one search view, as TS spells it on the wire.
/// Source: `presentation.ts:258` — the discriminant that keeps a search shape
/// from colliding with `ToolCallKind`.
pub fn SearchResultView::shape(self : SearchResultView) -> String {
  match self {
    Matches(_) => "matches"
    Paths(_) => "paths"
  }
}

///|
/// A completed file read rendered as a line-numbered, optionally
/// syntax-highlighted code view by a capable UI. The structured
/// `lines`/`path`/`lang`/`totalLines` fields cannot be reconstructed from the
/// model-facing result text alone, so the read tool projects them through its
/// `output.presentationMeta` and `presentResult` narrows that metadata back
/// into this view on live and replay paths alike.
/// Source: `presentation.ts:281` `ReadResultView`.
pub(all) struct ReadResultView {
  /// Replacement title for the completed call.
  title : String?
  /// The read file's path (the model-facing path; the bridge relativizes it).
  path : String
  /// The 1-based first line the window requested, preserved even when `lines`
  /// is empty so a UI knows where the window starts and where a continuation
  /// resumes.
  offset : Int
  /// The returned window's lines, in file order, each keeping its file line
  /// number.
  lines : Array[ReadFileLine]
  /// Exact total line count in the file, so a UI can show a "showing N of M"
  /// affordance.
  total_lines : Int
  /// A syntax-highlighting language hint derived from the file extension, or
  /// absent when the extension maps to no known language.
  lang : String?
  /// The model-facing result content with its envelope stripped, for a UI
  /// without the read capability.
  content : Array[@llm.ContentBlock]?
} derive(Eq, Debug)

///|
/// A read completed card.
/// Source: `presentation.ts:281`.
pub fn read_result_view(
  title? : String,
  path~ : String,
  offset~ : Int,
  lines~ : Array[ReadFileLine],
  total_lines~ : Int,
  lang? : String,
  content? : Array[@llm.ContentBlock],
) -> ReadResultView {
  { title, path, offset, lines, total_lines, lang, content, }
}

///|
/// One citeable source in a completed `WebSearchResultView`, the faithful
/// projection of one web-search source. The `dsh-web` Service Definition type
/// is authoritative; core cannot depend on it, so the two are declared
/// separately and MUST evolve together.
/// Source: `presentation.ts:318` `WebSource`.
pub(all) struct WebSource {
  /// The source URL.
  url : String
  /// The source title, when the provider returned one.
  title : String?
  /// A short excerpt or summary, when the provider returned one.
  snippet : String?
  /// Publication/crawl timestamp as a provider-supplied ISO-8601 string.
  published_at : String?
} derive(Eq, Debug)

///|
/// One web source.
/// Source: `presentation.ts:318`.
pub fn web_source(
  url : String,
  title? : String,
  snippet? : String,
  published_at? : String,
) -> WebSource {
  { url, title, snippet, published_at, }
}

///|
/// A completed web retrieval rendered as a structured card by a capable UI. One
/// `kind`-tagged union carries both shapes because both are web retrieval and a
/// UI renders them with one component family. The `kind` field here is this
/// union's own discriminant, NOT a `ToolCallKind`: the two values deliberately
/// match the tools' pending `ToolCallKind` so a call and its result read as one
/// category, but a new arm is a union edit plus a consumer branch, not any
/// arbitrary `ToolCallKind` value.
/// Source: `presentation.ts:346` `WebResultView`.
pub(all) enum WebResultView {
  Search(WebSearchResultView)
  Fetch(WebFetchResultView)
} derive(Eq, Debug)

///|
/// The `kind` tag of one web view, as TS spells it on the wire.
/// Source: `presentation.ts:346`.
pub fn WebResultView::kind(self : WebResultView) -> String {
  match self {
    Search(_) => "search"
    Fetch(_) => "fetch"
  }
}

///|
/// The completed state of a `web_search` call: the structured sources the
/// model cited, an optional provider answer, and whether the source list was
/// cut to the result cap.
/// Source: `presentation.ts:358` `WebSearchResultView`.
pub(all) struct WebSearchResultView {
  /// Replacement title for the completed call.
  title : String?
  /// The faithful, structured sources — the field render text cannot
  /// losslessly carry.
  sources : Array[WebSource]
  /// The provider-generated answer text, when any.
  answer : String?
  /// True when the web service cut the source list to honor the result cap.
  truncated : Bool
} derive(Eq, Debug)

///|
/// A web-search completed card.
/// Source: `presentation.ts:358`.
pub fn web_search_result_view(
  title? : String,
  sources~ : Array[WebSource],
  answer? : String,
  truncated~ : Bool,
) -> WebSearchResultView {
  { title, sources, answer, truncated, }
}

///|
/// The completed state of a `web_fetch` call: the fetched URL, its HTTP status,
/// and whether the content was cut. The body itself is already markdown in the
/// raw `tool/result` content, so this card carries only the retrieval summary.
/// Source: `presentation.ts:379` `WebFetchResultView`.
pub(all) struct WebFetchResultView {
  /// Replacement title for the completed call.
  title : String?
  /// The final URL after allowed redirects.
  url : String
  /// HTTP status code of the fetched response.
  status_code : Int
  /// True when the provider capped the decoded body, or the output cap or a
  /// pre-conversion source cut trimmed the rendered text.
  truncated : Bool
} derive(Eq, Debug)

///|
/// A web-fetch completed card.
/// Source: `presentation.ts:379`.
pub fn web_fetch_result_view(
  title? : String,
  url~ : String,
  status_code~ : Int,
  truncated~ : Bool,
) -> WebFetchResultView {
  { title, url, status_code, truncated, }
}

///|
/// The durable result projection handed to a `presentResult` presenter — the
/// state a completed card is built from on a live run and on a session-log
/// replay alike.
/// Source: `index.ts:285` `ToolResult`.
pub(all) struct ToolResult {
  /// The final model-facing content (or the rendered error text on failure).
  content : Array[@llm.ContentBlock]
  /// Whether the call failed.
  is_error : Bool
  /// The tool-private presentation payload projected by its output
  /// declaration, persisted verbatim on `tool/result`. Absent when the tool
  /// declared no projector or the call was nested under a composite transport.
  meta : Json?
} derive(Eq, Debug)

///|
/// One completed result projection.
/// Source: `index.ts:285`.
pub fn tool_result(
  content : Array[@llm.ContentBlock],
  is_error : Bool,
  meta? : Json,
) -> ToolResult {
  { content, is_error, meta, }
}
