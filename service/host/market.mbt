// Plugin market index registry + provider profiles + the OpenAI-compatible
// endpoint probe. Index docs follow plugin-market.mjs's format-1 shape
// (validation trimmed to the fields the SDK surface reads).

///|
pub async fn market_indexes(service : Service) -> Json {
  let indexes : Array[Json] = []
  for url in service.market_indexes.val {
    indexes.push(
      Json::object({
        "url": Json::string(url),
        "title": Json::string(match url.rev_find("/") {
          Some(index) => url.substring(start=index + 1)
          None => url
        }),
        "description": Json::string(""),
      }),
    )
  }
  Json::object({ "indexes": Json::array(indexes) })
}

///|
pub async fn set_market_indexes(service : Service, payload : Json) -> Json raise {
  let urls : Array[String] = match payload {
    Object(fields) =>
      match fields.get("urls") {
        Some(Array(items)) =>
          items.filter_map(fn(item) {
            match item {
              String(text) => Some(text)
              _ => None
            }
          })
        _ => []
      }
    _ => []
  }
  // http(s) only, dedup, order-preserving
  let cleaned : Array[String] = []
  for url in urls {
    if !(url.has_prefix("http://") || url.has_prefix("https://")) {
      continue
    }
    if !cleaned.contains(url) {
      cleaned.push(url)
    }
  }
  service.market_indexes.val = cleaned
  let runtime = service.config.val
  let fields : Map[String, Json] = match runtime {
    Object(entries) => entries
    _ => Map::new()
  }
  let _ = fields.set(
    "pluginMarketIndexes",
    Json::array(cleaned.map(fn(url) { Json::string(url) })),
  )
  service.config.val = Json::object(fields)
  persist_config(service)
  market_indexes(service)
}

///|
pub async fn market_search(service : Service, payload : Json) -> Json raise {
  let url = json_string(payload, "url")
  let doc = fetch_market_index(service, url)
  let entries : Array[Json] = match doc {
    Object(fields) =>
      match fields.get("plugins") {
        Some(Array(items)) => items
        _ => []
      }
    _ => []
  }
  let query_json = match payload {
    Object(fields) => fields.get("query").unwrap_or(Json::null())
    _ => Json::null()
  }
  let query_text = json_string(query_json, "text")
  let matched : Array[Json] = []
  for entry in entries {
    let name = json_string(entry, "name").to_lower()
    let title = json_string(entry, "title").to_lower()
    let description = json_string(entry, "description").to_lower()
    if query_text == "" || name.contains(query_text) || title.contains(query_text) || description.contains(query_text) {
      matched.push(entry)
    }
  }
  Json::object({
    "url": Json::string(url),
    "title": json_string(doc, "title"),
    "description": json_string(doc, "description"),
    "metadata": match doc {
      Object(fields) => fields.get("metadata").unwrap_or(Json::null())
      _ => Json::null()
    },
    "fetchedAt": Json::number(@async.now().to_double()),
    "entries": Json::array(matched),
    "total": Json::number(matched.length().to_double()),
    "nextOffset": Json::null(),
  })
}

///|
pub async fn market_detail(service : Service, query : Map[String, String]) -> Json raise {
  let url = query.get("url").unwrap_or("")
  let name = query.get("name").unwrap_or("")
  let doc = fetch_market_index(service, url)
  match doc {
    Object(fields) =>
      match fields.get("plugins") {
        Some(Array(items)) =>
          for entry in items {
            if json_string(entry, "name") == name {
              return Json::object({
                "status": Json::string("found"),
                "origin": Json::string("readme"),
                "path": Json::string(url),
                "markdown": Json::string(json_string(entry, "description")),
              })
            }
          }
        _ => ()
      }
    _ => ()
  }
  Json::object({ "status": Json::string("none") })
}

///|
/// Fetch + minimally validate an index doc (format 1).
async fn fetch_market_index(service : Service, url : String) -> Json raise {
  let _ = service
  if url == "" {
    raise Failure("plugin-market/invalid-index-url")
  }
  let reply = @async.with_timeout(15000, fn() {
    @http.get(url)
  }) catch {
    _ => raise Failure("plugin-market/fetch-failed: could not reach \{url}")
  }
  let (response, body) = reply
  if response.code != 200 {
    raise Failure("plugin-market/fetch-failed: http \{response.code}")
  }
  let text : String = try {
    body.text()
  } catch {
    _ => raise Failure("plugin-market/fetch-failed: unreadable body")
  }
  let doc : Json = try {
    @json.parse(text)
  } catch {
    _ => raise Failure("plugin-market/invalid-index")
  }
  if !(doc is Object(fields) && fields.get("plugins") is Some(Array(_))) {
    raise Failure("plugin-market/invalid-index")
  }
  doc
}

///|
/// providers snapshot: `{providers:[{route, ...profile, hasApiKey}], activeProvider}`.
fn providers_snapshot(service : Service) -> Json {
  let providers : Array[Json] = []
  match service.providers.val {
    Object(routes) =>
      for route, profile in routes {
        let fields : Map[String, Json] = Map::new()
        let _ = fields.set("route", Json::string(route))
        let mut has_key = false
        match profile {
          Object(entries) =>
            for key, value in entries {
              if key == "apiKey" {
                match value {
                  String(text) => has_key = text != ""
                  _ => has_key = false
                }
                continue
              }
              let _ = fields.set(key, value)
            }
          _ => ()
        }
        let _ = fields.set("hasApiKey", Json::boolean(has_key))
        providers.push(Json::object(fields))
      }
    _ => ()
  }
  Json::object({
    "providers": Json::array(providers),
    "activeProvider": match service.active_provider {
      "" => Json::null()
      route => Json::string(route)
    },
  })
}

///|
fn valid_provider_route(route : String) -> Bool {
  // ^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$
  if route == "" {
    return false
  }
  let chars = route.clamped_view().iter().collect()
  let mut prev_dash = false
  for i, ch in chars {
    if i == 0 {
      if !(ch >= 'a' && ch <= 'z') {
        return false
      }
      prev_dash = false
      continue
    }
    if ch == '-' {
      if prev_dash {
        return false
      }
      prev_dash = true
      continue
    }
    let is_digit = ch >= '0' && ch <= '9'
    let is_lower = ch >= 'a' && ch <= 'z'
    if !(is_digit || is_lower) {
      return false
    }
    prev_dash = false
  }
  !prev_dash
}

///|
pub async fn providers_update(service : Service, payload : Json) -> Json raise {
  let ops : Array[Json] = match payload {
    Object(fields) =>
      match fields.get("ops") {
        Some(Array(items)) => items
        _ => []
      }
    _ => []
  }
  let routes : Map[String, Json] = match service.providers.val {
    Object(entries) => entries
    _ => Map::new()
  }
  for op in ops {
    let kind = json_string(op, "op")
    let route = json_string(op, "route")
    if !valid_provider_route(route) {
      raise Failure("invalid provider route: \{route}")
    }
    match kind {
      "set" => {
        let profile = match op {
          Object(fields) => fields.get("profile").unwrap_or(Json::object(Map::new()))
          _ => Json::object(Map::new())
        }
        match profile {
          Object(entries) =>
            for key, value in entries {
              if key == "baseUrl" {
                if json_string(profile, "baseUrl") == "" {
                  raise Failure("invalid provider baseUrl")
                }
              }
            }
          _ => ()
        }
        routes[route] = profile
      }
      "unset" => {
        let _ = routes.remove(route)
        if service.active_provider == route {
          service.active_provider = ""
        }
      }
      "set-key" => {
        let api_key = json_string(op, "apiKey")
        let profile : Map[String, Json] = match routes.get(route) {
          Some(Object(entries)) => entries
          _ => Map::new()
        }
        let _ = profile.set("apiKey", Json::string(api_key))
        routes[route] = Json::object(profile)
      }
      "unset-key" => {
        match routes.get(route) {
          Some(Object(entries)) => {
            let _ = entries.remove("apiKey")
            routes[route] = Json::object(entries)
          }
          _ => raise Failure("unknown provider route: \{route}")
        }
      }
      _ => raise Failure("unknown provider op: \{kind}")
    }
  }
  service.providers.val = Json::object(routes)
  persist_config(service)
  providers_snapshot(service)
}

///|
pub async fn providers_activate(service : Service, payload : Json) -> Json raise {
  let route = json_string(payload, "route")
  let routes : Map[String, Json] = match service.providers.val {
    Object(entries) => entries
    _ => Map::new()
  }
  let profile = match routes.get(route) {
    Some(profile) => profile
    None => raise Failure("unknown provider route: \{route}")
  }
  service.active_provider = route
  let runtime : Map[String, Json] = match service.config.val {
    Object(entries) => entries
    _ => Map::new()
  }
  let _ = runtime.set("provider", Json::string(route))
  let model = json_string(payload, "model")
  if model != "" {
    let _ = runtime.set("model", Json::string(model))
  }
  let profile_model = json_string(profile, "model")
  if model == "" && profile_model != "" {
    let _ = runtime.set("model", Json::string(profile_model))
  }
  let base_url = json_string(profile, "baseUrl")
  if base_url != "" {
    let _ = runtime.set("baseUrl", Json::string(base_url))
    let _ = runtime.set("mode", Json::string("openai"))
  }
  let api_key = json_string(profile, "apiKey")
  if api_key != "" {
    let _ = runtime.set("apiKey", Json::string(api_key))
  }
  service.config.val = Json::object(runtime)
  persist_config(service)
  // Push the runtime config to the worker (provider/model/baseUrl/apiKey).
  let patch : Map[String, Json] = Map::new()
  for key in ["provider", "model", "baseUrl", "apiKey", "mode"] {
    match runtime.get(key) {
      Some(value) => {
        let _ = patch.set(key, value)
      }
      None => ()
    }
  }
  let _ = abi_data(service, "", "abi_set_llm_config", [Json::object(patch).stringify()])
  safe_config_snapshot(service)
}

///|
/// config without secrets, for activate/config responses.
fn safe_config_snapshot(service : Service) -> Json {
  let runtime = service.config.val
  let out : Map[String, Json] = Map::new()
  let mut has_key = false
  match runtime {
    Object(entries) =>
      for key, value in entries {
        if key == "apiKey" {
          match value {
            String(text) => has_key = text != ""
            _ => has_key = false
          }
          continue
        }
        if key == "providers" {
          continue
        }
        let _ = out.set(key, value)
      }
    _ => ()
  }
  let _ = out.set("hasApiKey", Json::boolean(has_key))
  Json::object(out)
}

///|
/// OpenAI-compatible /models probe. Reach/parse failures carry
/// "could not reach" (the SDK conformance asserts that substring).
pub async fn endpoint_models(service : Service, query : Map[String, String]) -> HttpReply {
  let _ = service
  let base_url = query.get("baseURL").unwrap_or("")
  if base_url == "" {
    return ok_reply(Json::object({ "url": Json::string(""), "models": Json::array([]) }))
  }
  let url = if base_url.has_suffix("/") {
    "\{base_url}models"
  } else {
    "\{base_url}/models"
  }
  let headers : Map[@http.CaseInsensitiveString, String] = Map::new()
  let api_key = query.get("apiKey").unwrap_or("")
  if api_key != "" {
    let _ = headers.set("Authorization", "Bearer \{api_key}")
  }
  let extra = query.get("headers").unwrap_or("")
  if extra != "" {
    let parsed : Json = try {
      @json.parse(extra)
    } catch {
      _ => Json::null()
    }
    match parsed {
      Object(entries) => {
        for key, value in entries {
          match value {
            String(text) => {
              let _ = headers.set(key, text)
            }
            _ => ()
          }
        }
      }
      _ => ()
    }
  }
  let response_and_body = @async.with_timeout(15000, fn() {
    @http.get(url, headers=headers)
  }) catch {
    _ =>
      return err_reply(502, "could not reach \{base_url}: connection failed")
  }
  let (response, body) = response_and_body
  if response.code == 401 || response.code == 403 {
    return err_reply(
      502,
      "could not reach \{base_url}: check the API key (http \{response.code})",
    )
  }
  if response.code != 200 {
    return err_reply(502, "could not reach \{base_url}: http \{response.code}")
  }
  let text : String = try {
    body.text()
  } catch {
    _ => return err_reply(502, "could not reach \{base_url}: unreadable body")
  }
  let doc : Json = try {
    @json.parse(text)
  } catch {
    _ => return err_reply(502, "could not reach \{base_url}: invalid JSON body")
  }
  let models : Array[Json] = match doc {
    Object(fields) =>
      match fields.get("data") {
        Some(Array(items)) => items
        _ =>
          return err_reply(
            502,
            "could not reach \{base_url}: no models in response",
          )
      }
    _ =>
      return err_reply(
        502,
        "could not reach \{base_url}: unexpected response shape",
      )
  }
  let mapped : Array[Json] = []
  for model in models {
    mapped.push(
      Json::object({
        "id": Json::string(json_string(model, "id")),
        "name": match model {
          Object(fields) => fields.get("name").unwrap_or(Json::null())
          _ => Json::null()
        },
        "contextWindow": match model {
          Object(fields) => fields.get("context_window").unwrap_or(Json::null())
          _ => Json::null()
        },
        "maxTokens": match model {
          Object(fields) => fields.get("max_tokens").unwrap_or(Json::null())
          _ => Json::null()
        },
      }),
    )
  }
  ok_reply(
    Json::object({
      "url": Json::string(url),
      "models": Json::array(mapped),
    }),
  )
}
