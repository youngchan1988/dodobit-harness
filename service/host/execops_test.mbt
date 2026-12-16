// Unit tests for the exec seam: the regex engine, the diff computation, and
// the fs/search ops against a temp directory.

///|
test "regex engine basics" {
  let re = @host.Regex::parse("hello")
  assert_true(re.matches("say hello world"))
  assert_false(re.matches("say bye world"))
  let anchor = @host.Regex::parse("^foo$")
  assert_true(anchor.matches("foo"))
  assert_false(anchor.matches("afoo"))
  let star = @host.Regex::parse("ab*c")
  assert_true(star.matches("ac"))
  assert_true(star.matches("abbbbc"))
  let alt = @host.Regex::parse("cat|dog")
  assert_true(alt.matches("hotdog"))
  assert_true(alt.matches("cattery"))
  assert_false(alt.matches("cow"))
  let class = @host.Regex::parse("[a-c]+x")
  assert_true(class.matches("bbax"))
  // search semantics like JS .test: the "ax" substring matches
  assert_true(class.matches("ddax"))
  assert_false(class.matches("ddd"))
  let neg = @host.Regex::parse("[^0-9]+")
  assert_true(neg.matches("abc"))
  assert_false(neg.matches("123"))
  let quant = @host.Regex::parse("a{2,3}b")
  assert_true(quant.matches("aab"))
  assert_true(quant.matches("aaab"))
  assert_false(quant.matches("ab"))
  // search semantics: the "aaab" substring matches
  assert_true(quant.matches("aaaab"))
  let dot = @host.Regex::parse("a.c")
  assert_true(dot.matches("abc"))
  assert_false(dot.matches("ac"))
}

///|
test "regex parse rejects malformed patterns" {
  let mut rejected = 0
  for pattern in ["[unclosed", "(unclosed", "a{2,1}", "trailing\\"] {
    try {
      let _ = @host.Regex::parse(pattern)
    } catch {
      _ => rejected = rejected + 1
    }
  }
  assert_eq(rejected, 4)
}

///|
test "glob to regex conversion" {
  let re = @host.glob_to_regex("*.mbt")
  assert_true(re.matches("main.mbt"))
  assert_false(re.matches("src/main.mbt"))
  let deep = @host.glob_to_regex("**/*.txt")
  assert_true(deep.matches("a/b/c.txt"))
  assert_true(deep.matches("c.txt"))
  assert_false(deep.matches("a/b/c.mbt"))
}

///|
test "compute diff hunks" {
  let diff = @host.compute_diff("line1\nline2\nline3", "line1\nCHANGED\nline3")
  assert_eq(diff.additions, 1)
  assert_eq(diff.deletions, 1)
  assert_eq(diff.hunks.length(), 1)
  assert_eq(diff.truncated, false)
  let same = @host.compute_diff("same", "same")
  assert_eq(same.additions, 0)
}

///|
async test "read write edit glob grep ops" {
  let dir = @fs.tmpdir(prefix="dodobit-exec-test-")
  let service = @host.Service::new(dir, "")
  // write (create)
  let created = @host.exec_dispatch(
    service,
    "{\"op\":\"write\",\"path\":\"notes/hello.txt\",\"content\":\"hello world\\nsecond line\\n\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(created.contains("\"created\":true"))
  assert_true(created.contains("hello world"))
  // read
  let read = @host.exec_dispatch(
    service,
    "{\"op\":\"read\",\"path\":\"notes/hello.txt\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(read.contains("\"startLine\":1"))
  assert_true(read.contains("hello world"))
  // read-before-write refusal (fresh service = nothing observed)
  let stranger = @host.Service::new(dir, "")
  let refused = @host.exec_dispatch(
    stranger,
    "{\"op\":\"write\",\"path\":\"notes/hello.txt\",\"content\":\"x\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(refused.contains("file has not been read"))
  // edit after read (same service observed it via write)
  let edited = @host.exec_dispatch(
    service,
    "{\"op\":\"edit\",\"path\":\"notes/hello.txt\",\"oldString\":\"hello world\",\"newString\":\"hi world\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(edited.contains("\"count\":1"))
  // ambiguous edit
  @host.exec_dispatch(
    service,
    "{\"op\":\"write\",\"path\":\"notes/dupe.txt\",\"content\":\"aaa\\naaa\\n\",\"cwd\":\"" + dir + "\"}",
  ) |> ignore
  let ambiguous = @host.exec_dispatch(
    service,
    "{\"op\":\"edit\",\"path\":\"notes/dupe.txt\",\"oldString\":\"aaa\",\"newString\":\"bbb\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(ambiguous.contains("Found 2 occurrences"))
  // glob
  let globbed = @host.exec_dispatch(
    service,
    "{\"op\":\"glob\",\"pattern\":\"**/*.txt\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(globbed.contains("hello.txt"))
  // grep
  let grep = @host.exec_dispatch(
    service,
    "{\"op\":\"grep\",\"pattern\":\"second\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(grep.contains("hello.txt"))
  assert_true(grep.contains("\"line\":2"))
  // invalid grep pattern
  let bad = @host.exec_dispatch(
    service,
    "{\"op\":\"grep\",\"pattern\":\"[unclosed\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(bad.contains("invalid pattern"))
  // shell
  let shell = @host.exec_dispatch(
    service,
    "{\"op\":\"shell\",\"command\":\"echo shell-ok\",\"cwd\":\"" + dir + "\"}",
  )
  assert_true(shell.contains("shell-ok"))
  assert_true(shell.contains("\"exitCode\":0"))
  // shell timeout marker
  let timed = @host.exec_dispatch(
    service,
    "{\"op\":\"shell\",\"command\":\"sleep 5\",\"timeoutMs\":200,\"cwd\":\"" + dir + "\"}",
  )
  assert_true(timed.contains("\"timedOut\":true"))
}

///|
async test "background jobs spawn read kill" {
  let dir = @fs.tmpdir(prefix="dodobit-jobs-test-")
  let service = @host.Service::new(dir, "")
  @async.with_task_group() <| group => {
    service.group.val = Some(group)
    let spawned = @host.exec_dispatch(
      service,
      "{\"op\":\"job_spawn\",\"command\":\"echo job-output-xyz\",\"cwd\":\"" + dir + "\"}",
    )
    assert_true(spawned.contains("job-1"))
    // poll until the stream carries the echo output
    let mut seen = false
    for _i in 0..<50 {
      @async.sleep(40)
      let read = @host.exec_dispatch(
        service,
        "{\"op\":\"job_read\",\"jobId\":\"job-1\",\"from\":0}",
      )
      if read.contains("job-output-xyz") {
        seen = true
        break
      }
    }
    assert_true(seen)
    let killed = @host.exec_dispatch(
      service,
      "{\"op\":\"job_kill\",\"jobId\":\"job-1\"}",
    )
    assert_true(killed.contains("\"killed\":true"))
  }
}
