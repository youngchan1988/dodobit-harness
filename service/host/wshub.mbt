// The /ws endpoint: WebSocket upgrade over the HTTP server, hello frame,
// ping→pong, and a pump forwarding every bus frame to the client. Mirrors
// host.mjs's WebSocket mount.

///|
pub async fn handle_ws(
  service : Service,
  request : @http.Request,
  conn : @http.ServerConnection,
) -> Unit {
  let ws = @websocket.Conn::from_http_server(request, conn) catch {
    _ => return
  }
  // hello: the first frame every client sees
  let config = service.config.val
  let hello = Json::object({
    "type": Json::string("hello"),
    "mode": Json::string(config_field(config, "mode").unwrap_or("mock")),
    "provider": Json::string(config_field(config, "provider").unwrap_or("mock")),
    "model": Json::string(config_field(config, "model").unwrap_or("mock-chat")),
  })
  ws.send_text(hello.stringify())
  // client reader: only `{"type":"ping"}` is defined → answer `pong`; a
  // close frame tears the subscription down (the client otherwise waits for
  // the close handshake forever).
  let sub = service.bus.subscribe()
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      while true {
        let message = try {
          ws.recv()
        } catch {
          _ => {
            ws.close()
            service.bus.unsubscribe(sub)
            return
          }
        }
        let text : String = try {
          message.read_all().text()
        } catch {
          _ => continue
        }
        let parsed : Json = try {
          @json.parse(text)
        } catch {
          _ => continue
        }
        let is_ping = parsed is Object(fields) && fields.get("type") is Some(String("ping"))
        if is_ping {
          let pong = Json::object({ "type": Json::string("pong") })
          let sent = try {
            ws.send_text(pong.stringify())
            true
          } catch {
            _ => false
          }
          if !sent {
            ws.close()
            service.bus.unsubscribe(sub)
            return
          }
        }
      }
    }
    // subscription pump: forward every bus frame verbatim
    while true {
      let frame = sub.get()
      let sent = try {
        ws.send_text(frame.stringify())
        true
      } catch {
        _ => false
      }
      if !sent {
        ws.close()
        service.bus.unsubscribe(sub)
        return
      }
    }
  }
}

///|
fn config_field(config : Json, key : String) -> String? {
  match config {
    Object(fields) =>
      match fields.get(key) {
        Some(String(text)) => Some(text)
        _ => None
      }
    _ => None
  }
}
