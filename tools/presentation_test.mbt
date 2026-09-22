// Blackbox tests for the tool render-intent vocabulary and for the two
// presenters `define_tool` carries.
//
// The presenter cases mirror `tools.spec.ts:2760-2827`; the vocabulary cases
// are pinned against `presentation.ts` and the subsystem prose
// (`docs/subsystems/tools.md:474-490`), because the TS module is types only and
// its spec coverage is the surface table in that document.

///|
test "presentCall/presentResult thread onto the ToolDefinition with the call's arguments (tools.spec.ts:2779)" {
  let tool = fixture({
    name: "demo",
    description: "demo",
    parameters: jobj({
      "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
      "n": jobj({ "type": jstr("number") }),
    }),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: Some(fn(args) {
      Some(
        @tools.ToolCallView::Generic(
          @tools.generic_call_view(
            "Open " + path_of(args),
            kind=@tools.ToolCallKind::Read,
            raw_input=Json::string(path_of(args)),
          ),
        ),
      )
    }),
    present_result: Some(fn(args, result) {
      Some(
        @tools.ToolResultView::Generic(
          @tools.generic_result_view(
            title="Opened " + path_of(args),
            content=result.content,
          ),
        ),
      )
    }),
    finalize_content: None,
    execute: fn(_args, _exec) { [] },
  })
  let args = jobj({ "path": jstr("/a"), "n": jnum(2.0) })
  assert_eq(
    tool.present_call.unwrap()(args),
    Some(
      @tools.ToolCallView::Generic(
        @tools.generic_call_view(
          "Open /a",
          kind=@tools.ToolCallKind::Read,
          raw_input=Json::string("/a"),
        ),
      ),
    ),
  )
  let block = @llm.Text({ text: "x", })
  assert_eq(
    tool.present_result.unwrap()(args, @tools.tool_result([block], false)),
    Some(
      @tools.ToolResultView::Generic(
        @tools.generic_result_view(title="Opened /a", content=[block]),
      ),
    ),
  )
}

///|
test "a tool without presentCall/presentResult leaves them absent (tools.spec.ts:2808)" {
  let tool = fixture({
    name: "plain",
    description: "plain",
    parameters: jobj({
      "x": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    }),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { [] },
  })
  assert_true(tool.present_call is None)
  assert_true(tool.present_result is None)
}

///|
test "presenters validate softly: malformed args return None, never raise (tools.spec.ts:2816)" {
  let tool = fixture({
    name: "demo",
    description: "demo",
    parameters: jobj({
      "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    }),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: Some(fn(args) {
      Some(
        @tools.ToolCallView::Generic(@tools.generic_call_view(path_of(args))),
      )
    }),
    present_result: Some(fn(args, result) {
      Some(
        @tools.ToolResultView::Generic(
          @tools.generic_result_view(
            title=path_of(args),
            content=result.content,
          ),
        ),
      )
    }),
    finalize_content: None,
    execute: fn(_args, _exec) { [] },
  })
  // Unlike `execute` (which rejects with `ToolArgsError`), the display methods
  // soft-validate and fall back so a UI never crashes replaying an old or
  // foreign log entry. Neither call may raise, and neither may produce a view.
  assert_true(tool.present_call.unwrap()(jobj({})) is None)
  assert_true(
    tool.present_result.unwrap()(
      jobj({ "wrong": jnum(1.0) }),
      @tools.tool_result([], false),
    )
    is None,
  )
  // The well-formed arguments still reach the presenter.
  assert_true(
    tool.present_call.unwrap()(jobj({ "path": jstr("/ok") })) is Some(_),
  )
}

///|
test "a pending card is tagged generic, terminal, or diff (presentation.ts:46)" {
  assert_eq(
    @tools.ToolCallView::Generic(@tools.generic_call_view("read a file")).card(),
    "generic",
  )
  assert_eq(
    @tools.ToolCallView::Terminal(@tools.terminal_call_view("pwd", cwd="/w")).card(),
    "terminal",
  )
  assert_eq(
    @tools.ToolCallView::Diff(
      @tools.diff_call_view("Write a.txt", [
        @tools.file_diff("a.txt", None, "hello"),
      ]),
    ).card(),
    "diff",
  )
}

///|
test "the generic call kind defaults to other and round-trips its wire word (presentation.ts:15)" {
  let view = @tools.generic_call_view("t")
  assert_true(view.kind is None)
  assert_eq(@tools.ToolCallKind::Other.name(), "other")
  for
    kind in [
      @tools.ToolCallKind::Read,
      @tools.ToolCallKind::Edit,
      @tools.ToolCallKind::Delete,
      @tools.ToolCallKind::Move,
      @tools.ToolCallKind::Search,
      @tools.ToolCallKind::Execute,
      @tools.ToolCallKind::Fetch,
      @tools.ToolCallKind::Other,
    ] {
    assert_eq(@tools.ToolCallKind::of_name(kind.name()), Some(kind))
  }
  // Total over a word outside the vocabulary, because a UI may read a kind off
  // a foreign log entry.
  assert_true(@tools.ToolCallKind::of_name("teleport") is None)
}

///|
test "a completed card is tagged generic, terminal, diff, search, read, or web (presentation.ts:140)" {
  assert_eq(
    @tools.ToolResultView::Generic(@tools.generic_result_view()).card(),
    "generic",
  )
  assert_eq(
    @tools.ToolResultView::Terminal(
      @tools.terminal_result_view(output="ok", exit_code=0),
    ).card(),
    "terminal",
  )
  assert_eq(
    @tools.ToolResultView::Diff(
      @tools.diff_result_view(diffs=[
        @tools.file_diff("a.txt", Some("old"), "new"),
      ]),
    ).card(),
    "diff",
  )
  assert_eq(
    @tools.ToolResultView::Search(
      @tools.SearchResultView::Paths(
        @tools.search_paths_result_view(paths=["a"], truncated=false, total=1),
      ),
    ).card(),
    "search",
  )
  assert_eq(
    @tools.ToolResultView::Read(
      @tools.read_result_view(
        path="/a",
        offset=1,
        lines=[@tools.read_file_line(1, "hi")],
        total_lines=1,
      ),
    ).card(),
    "read",
  )
  assert_eq(
    @tools.ToolResultView::Web(
      @tools.WebResultView::Fetch(
        @tools.web_fetch_result_view(
          url="https://x",
          status_code=200,
          truncated=false,
        ),
      ),
    ).card(),
    "web",
  )
}

///|
test "a search view discriminates its two shapes without colliding with ToolCallKind (presentation.ts:258)" {
  let matches = @tools.SearchResultView::Matches(
    @tools.search_matches_result_view(
      files=[
        @tools.search_file_matches("a.txt", [
          @tools.search_line_match(3, "needle"),
        ]),
      ],
      truncated=true,
      total=9,
    ),
  )
  assert_eq(matches.shape(), "matches")
  let paths = @tools.SearchResultView::Paths(
    @tools.search_paths_result_view(paths=[], truncated=false, total=0),
  )
  assert_eq(paths.shape(), "paths")
  // `shape` is not a `ToolCallKind` value, so a bridge can read both off one
  // view without a collision.
  assert_true(@tools.ToolCallKind::of_name(matches.shape()) is None)
  match matches {
    Matches(view) => {
      // A capped result never reads as complete.
      assert_true(view.truncated)
      assert_eq(view.total, 9)
      assert_eq(view.files[0].matches[0].line_number, 3)
    }
    Paths(_) => abort("the matches arm must survive the read")
  }
}

///|
test "a web view tags its two kinds the way the pending call kind reads (presentation.ts:346)" {
  let search = @tools.WebResultView::Search(
    @tools.web_search_result_view(
      sources=[@tools.web_source("https://a", title="A", snippet="s")],
      truncated=false,
    ),
  )
  assert_eq(search.kind(), "search")
  assert_eq(
    @tools.ToolCallKind::of_name(search.kind()),
    Some(@tools.ToolCallKind::Search),
  )
  let fetch = @tools.WebResultView::Fetch(
    @tools.web_fetch_result_view(
      url="https://a",
      status_code=404,
      truncated=true,
    ),
  )
  assert_eq(fetch.kind(), "fetch")
  match fetch {
    Fetch(view) => {
      assert_eq(view.status_code, 404)
      assert_true(view.truncated)
    }
    Search(_) => abort("the fetch arm must survive the read")
  }
}

///|
test "a read view keeps the window's own line numbering and its fallback content (presentation.ts:281)" {
  let block = @llm.Text({ text: "1\thi", })
  let view = @tools.read_result_view(
    path="/a.txt",
    offset=40,
    lines=[@tools.read_file_line(40, "hi")],
    total_lines=99,
    lang="txt",
    content=[block],
  )
  // The window keeps the FILE's numbering, and `offset` survives even an empty
  // window so a continuation knows where it resumes.
  assert_eq(view.lines[0].number, 40)
  assert_eq(view.offset, 40)
  assert_eq(view.total_lines, 99)
  assert_eq(view.lang, Some("txt"))
  assert_eq(view.content, Some([block]))
  let empty = @tools.read_result_view(
    path="/a.txt",
    offset=200,
    lines=[],
    total_lines=99,
  )
  assert_eq(empty.offset, 200)
  assert_true(empty.lang is None)
  assert_true(empty.content is None)
}

///|
test "a terminal view reports an exit code or a signal, never both (presentation.ts:163)" {
  let exited = @tools.terminal_result_view(output="done", exit_code=0)
  assert_eq(exited.exit_code, Some(0))
  assert_true(exited.signal is None)
  let killed = @tools.terminal_result_view(output="", signal="SIGTERM")
  assert_true(killed.exit_code is None)
  assert_eq(killed.signal, Some("SIGTERM"))
}

///|
test "a diff of a new file carries no prior text (presentation.ts:34)" {
  let created = @tools.file_diff("new.txt", None, "body")
  assert_true(created.old_text is None)
  let overwritten = @tools.file_diff("old.txt", None, "body")
  // An overwrite is also `None`: a call-time presenter has no access to the
  // file's prior content.
  assert_true(overwritten.old_text is None)
  let edited = @tools.file_diff("old.txt", Some("before"), "after")
  assert_eq(edited.old_text, Some("before"))
}

///|
test "a file location focuses an optional 1-based line (presentation.ts:23)" {
  assert_true(@tools.file_location("/a").line is None)
  assert_eq(@tools.file_location("/a", line=7).line, Some(7))
}

///|
test "a result projection defaults to no presentation metadata (index.ts:285)" {
  let plain = @tools.tool_result([], true)
  assert_true(plain.is_error)
  assert_true(plain.meta is None)
  let projected = @tools.tool_result([], false, meta=jobj({ "k": jstr("v") }))
  assert_eq(projected.meta, Some(jobj({ "k": jstr("v") })))
}

///|
/// The `path` field of one arguments object, or `""`.
fn path_of(args : Json) -> String {
  match args {
    Object(fields) =>
      match fields.get("path") {
        Some(String(value)) => value
        _ => ""
      }
    _ => ""
  }
}
