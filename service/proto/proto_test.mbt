// Round-trips: every control frame and seam frame survives encode → parse.

///|
test "control frames round-trip" {
  let frames : Array[@proto.ControlFrame] = [
    Init(
      @json.parse(
        "{\"provider\":\"mock\",\"model\":\"mock-chat\",\"compactionThreshold\":3000}",
      ),
    ),
    Call("c1", "abi_create_session", [""]),
    Call("c2", "abi_rename_session", ["s1", "new title"]),
    Config(@json.parse("{\"mode\":\"mock\"}")),
    Ready(@json.parse("{\"sessions\":0}")),
    Status(@json.parse("{\"sessions\":0}")),
    Result("c1", true, @json.parse("{\"sessionId\":\"s1\"}")),
    Result("c2", false, Json::string("no such session")),
    Event(@json.parse("{\"type\":\"session-event\",\"sessionId\":\"s1\"}")),
    Log("booting"),
    Fatal("boom"),
  ]
  for frame in frames {
    let line = @proto.encode_control(frame)
    let back = @proto.parse_control_line(line)
    assert_eq(control_kind(back), control_kind(frame))
  }
}

///|
fn control_kind(frame : @proto.ControlFrame) -> String {
  match frame {
    Init(_) => "init"
    Call(id, fn_name, args) => "call:\{id}:\{fn_name}:\{args.length()}"
    Config(_) => "config"
    Ready(_) => "ready"
    Status(_) => "status"
    Result(id, ok, _) => "result:\{id}:\{ok}"
    Event(_) => "event"
    Log(_) => "log"
    Fatal(_) => "fatal"
  }
}

///|
test "seam requests and replies round-trip" {
  let requests : Array[@proto.SeamRequest] = [
    Fs("q1", "read", "s1", ""),
    Fs("q2", "append", "s1", "{\"x\":1}\n"),
    Fs("q3", "list", "", ""),
    Exec("q4", "{\"op\":\"shell\",\"cwd\":\"/tmp\",\"command\":\"pwd\"}"),
    Llm("q5", "{\"provider\":\"mock\"}"),
    Decision("q6", "{\"kind\":\"approval\",\"body\":{\"toolName\":\"bash\"}}"),
  ]
  for request in requests {
    let line = @proto.encode_seam_request(request)
    let back = @proto.parse_seam_line(line)
    let same = match (request, back) {
      (Fs(_, op, session, content), Fs(_, op2, session2, content2)) =>
        op == op2 && session == session2 && content == content2
      (Exec(_, a), Exec(_, b)) => a == b
      (Llm(_, a), Llm(_, b)) => a == b
      (Decision(_, a), Decision(_, b)) => a == b
      _ => false
    }
    assert_eq(same, true)
  }
  let replies : Array[@proto.SeamReply] = [
    Final("q1", true, "{\"a\":1}\nline2", ""),
    Final("q2", false, "", "no such session"),
    Chunk("q5", "{\"t\":\"text\",\"i\":0,\"d\":\"hi\"}"),
    Abort("q5"),
  ]
  for reply in replies {
    let line = @proto.encode_seam_reply(reply)
    let back = @proto.parse_seam_reply(line)
    let same = match (reply, back) {
      (Final(id, ok, raw, _), Final(id2, ok2, raw2, _)) =>
        id == id2 && ok == ok2 && raw == raw2
      (Chunk(id, line), Chunk(id2, line2)) => id == id2 && line == line2
      (Abort(id), Abort(id2)) => id == id2
      _ => false
    }
    assert_eq(same, true)
  }
}

///|
test "parse rejects malformed lines" {
  let mut rejected = 0
  for text in ["", "not json", "{\"type\":\"??\"}", "[1,2]"] {
    try {
      let _ = @proto.parse_control_line(text)
    } catch {
      _ => rejected = rejected + 1
    }
  }
  assert_eq(rejected, 4)
  let mut seam_rejected = 0
  for text in ["", "nope", "{\"kind\":\"magic\",\"id\":\"x\"}"] {
    try {
      let _ = @proto.parse_seam_line(text)
    } catch {
      _ => seam_rejected = seam_rejected + 1
    }
  }
  assert_eq(seam_rejected, 3)
}
