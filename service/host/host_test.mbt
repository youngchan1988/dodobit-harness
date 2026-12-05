// Integration test: the real worker binary + seam channel end to end.
// Requires the worker to be built; set DODOBIT_TEST_WORKER to its path.
// Skips silently when unset (`moon build cmd/worker --target native` first).

///|
async test "worker boots, creates a session, and completes a mock turn" {
  let worker_path = @env.get_env_var("DODOBIT_TEST_WORKER")
  guard worker_path is Some(worker_path) else { return }
  let data_dir = @fs.tmpdir(prefix="dodobit-host-test-")
  @host.prepare_data_dir(data_dir)
  let service = @host.Service::new(data_dir, worker_path)
  let events : Array[Json] = []
  @async.with_task_group <| group => {
    let _worker = @host.boot_service(group, service)
    let sub = service.bus.subscribe()
    group.spawn_bg(no_wait=true) <| () => {
      // Drain the bus into the assertion list for the whole scenario.
      while true {
        let frame = sub.get()
        events.push(frame)
      }
    }
    // 1. create session
    let created = @host.service_call(service, "", "abi_create_session", [""])
    let session_id = @host.envelope_field_string(created, "sessionId")
    guard session_id is Some(session_id) else {
      fail("create session returned no sessionId: \{created}")
    }
    // 2. a full mock turn (echo)
    @host.clear_cancel(service, session_id)
    let turn = @host.service_call(
      service,
      session_id,
      "abi_send_message",
      [session_id, "hello host test"],
    )
    assert_eq(@host.envelope_ok(turn), true)
    // 3. the durable event stream saw the turn
    let kinds = event_types(events, session_id)
    assert_true(kinds.contains("turn/start"))
    assert_true(kinds.contains("user/message"))
    assert_true(kinds.contains("assistant/message"))
    assert_true(kinds.contains("turn/end"))
    // 4. listing reflects the session
    let listed = @host.service_call(service, "", "abi_list_sessions", [""])
    let ids = @host.envelope_array_ids(listed)
    assert_true(ids.contains(session_id))
    @host.service_worker(service) |> shutdown_worker
  }
  let _ = events
}

///|
async test "approval decision round trip allows the tool call" {
  let worker_path = @env.get_env_var("DODOBIT_TEST_WORKER")
  guard worker_path is Some(worker_path) else { return }
  let data_dir = @fs.tmpdir(prefix="dodobit-host-test-decision-")
  @host.prepare_data_dir(data_dir)
  let service = @host.Service::new(data_dir, worker_path)
  @async.with_task_group <| group => {
    let _worker = @host.boot_service(group, service)
    let sub = service.bus.subscribe()
    // The decision answerer: watch for the decision-request frame and allow.
    group.spawn_bg(no_wait=true) <| () => {
      while true {
        let frame = sub.get()
        match frame {
          Object(fields) =>
            if fields.get("type") is Some(String("decision-request")) {
              let id = match fields.get("id") {
                Some(String(text)) => text
                _ => ""
              }
              if id != "" {
                let answer = try {
                  @json.parse("{\"action\":\"allow\"}")
                } catch {
                  _ => Json::null()
                }
                let _ = @host.deliver_decision(service, id, answer)
              }
            }
          _ => ()
        }
      }
    }
    let created = @host.service_call(service, "", "abi_create_session", [""])
    let session_id = @host.envelope_field_string(created, "sessionId")
    guard session_id is Some(session_id) else {
      fail("create session returned no sessionId")
    }
    // policy ask + /run triggers the host_echo approval gate
    let _ = @host.service_call(
      service,
      "",
      "abi_set_approval_policy",
      ["{\"policy\":\"ask\"}"],
    )
    @host.clear_cancel(service, session_id)
    let turn = @host.service_call(
      service,
      session_id,
      "abi_send_message",
      [session_id, "/run hello decision"],
    )
    assert_eq(@host.envelope_ok(turn), true)
    let _ = @host.service_call(
      service,
      "",
      "abi_set_approval_policy",
      ["{\"policy\":\"never\"}"],
    )
    @host.service_worker(service) |> shutdown_worker
  }
}

///|
fn shutdown_worker(worker : @host.Worker?) -> Unit {
  match worker {
    Some(worker) => worker.shutdown()
    None => ()
  }
}

///|
fn event_types(events : Array[Json], session_id : String) -> Array[String] {
  let kinds : Array[String] = []
  for frame in events {
    match frame {
      Object(fields) =>
        if fields.get("type") is Some(String("session-event")) {
          match fields.get("sessionId") {
            Some(String(frame_session)) =>
              if frame_session == session_id {
                match fields.get("event") {
                  Some(event) =>
                    match @host.event_type_of(event) {
                      Some(kind) => kinds.push(kind)
                      None => ()
                    }
                  None => ()
                }
              }
            _ => ()
          }
        }
      _ => ()
    }
  }
  kinds
}

///|
test "mock llm command language" {
  // /run produces a host_echo tool call
  let request = "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"/run ping\"}]}]}"
  let records = @host.mock_llm_dispatch(request, false)
  assert_true(records.contains("\"name\":\"host_echo\""))
  assert_true(records.contains("tool_calls"))
  // plain text echoes
  let plain = @host.mock_llm_dispatch(
    "{\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"say hi\"}]}]}",
    false,
  )
  assert_true(plain.contains("echo: say hi"))
  // cancelled flag short-circuits
  let cancelled = @host.mock_llm_dispatch(request, true)
  assert_true(cancelled.contains("cancelled"))
  // tool-result step two
  let step2 = @host.mock_llm_dispatch(
    "{\"messages\":[{\"role\":\"user\",\"content\":[]},{\"role\":\"tool\",\"content\":[{\"type\":\"text\",\"text\":\"done output\"}]}]}",
    false,
  )
  assert_true(step2.contains("tool: done output"))
  // compaction pass
  let compaction = @host.mock_llm_dispatch(
    "{\"purpose\":\"compaction\",\"messages\":[]}",
    false,
  )
  assert_true(compaction.contains("Primary Request and Intent"))
}
