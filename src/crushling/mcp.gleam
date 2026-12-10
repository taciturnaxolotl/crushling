//// A small MCP server over Streamable HTTP, so each thread's agent can use
//// crushling's Slack tools.
////
//// Every thread has its own endpoint, `/mcp/<key>`, guarded by a bearer
//// token derived from a secret only the bridge knows (`token`). The agent gets its
//// key and token through its environment (`env`), and its crush.json
//// points at the endpoint (`provider.config`). Requests are answered
//// with plain JSON; there is no server-initiated stream.

import crushling/agent/env as agent_env
import crushling/sandbox_http
import crushling/token as bearer
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import mist

pub type Tool {
  Tool(name: String, description: String, input_schema: Json)
}

/// Runs a tool for a thread: the thread's key, the tool's name, and its
/// arguments. The text is the tool's result; an error is shown to the
/// agent as a failed call.
pub type Call =
  fn(String, String, Dynamic) -> Result(String, String)

/// The token a thread presents.
pub fn token(secret: String, key: String) -> String {
  bearer.mint(secret, bearer.Mcp, key)
}

/// The environment a thread's agent needs to reach its endpoint.
pub fn env(secret: String, key: String) -> List(String) {
  [
    agent_env.pair(agent_env.thread, key),
    agent_env.pair(agent_env.mcp_token, token(secret, key)),
  ]
}

const protocol_version = "2025-06-18"

const instructions =
  "These tools reach the Slack conversation you are working in. Read it, look around the workspace's channels, post an update, or move the work into a code channel when it involves changing a repository. Files go through shell commands instead: `crushling-share <path> [comment]` uploads a file from your workspace into the conversation (a screenshot, a log, a build artifact), and `crushling-fetch <file_id> [dest]` downloads a file someone attached, into .slack/ by default. A message forwarded or linked in the conversation is from this same workspace, whatever its link's address: read it and its replies with read_channel, not over the web. To count, rank, search or filter what was said, read with to_file and work on the file with jq; reading pages and counting by eye gets it wrong.\n\nYour replies are shown in Slack as standard markdown, so write it plainly and let Slack render it: **bold**, `code`, [links](https://example.com), lists, task lists (- [ ] and - [x]), block quotes, tables for anything with columns, and fenced code with its language (```python) for code and logs. Headings all render the same size, so use few. Images become plain links. Write a person as <@U0123> and a channel as <#C0123>, which Slack turns into names; a person mentioned this way is notified, so mention someone only when you need them. Lead with the answer, then the detail."

/// Answer one JSON-RPC message. Notifications and responses get nothing
/// back.
pub fn respond(
  body: String,
  key: String,
  tools: List(Tool),
  call: Call,
) -> Option(String) {
  respond_with(body, key, tools, call, "")
}

/// `respond`, with `notes` added to the instructions the agent gets.
pub fn respond_with(
  body: String,
  key: String,
  tools: List(Tool),
  call: Call,
  notes: String,
) -> Option(String) {
  let id_decoder =
    decode.one_of(decode.int |> decode.map(json.int), [
      decode.string |> decode.map(json.string),
    ])
  let message = {
    use id <- decode.optional_field("id", None, decode.optional(id_decoder))
    use method <- decode.optional_field("method", "", decode.string)
    use params <- decode.optional_field("params", dynamic.nil(), decode.dynamic)
    decode.success(#(id, method, params))
  }
  case json.parse(body, message) {
    Error(_) -> Some(error_reply(json.null(), -32_700, "parse error"))
    Ok(#(None, _, _)) -> None
    Ok(#(Some(id), method, params)) ->
      Some(case method {
        "initialize" -> {
          let version =
            decode.run(params, decode.at(["protocolVersion"], decode.string))
            |> result.unwrap(protocol_version)
          ok_reply(
            id,
            json.object([
              #("protocolVersion", json.string(version)),
              #(
                "capabilities",
                json.object([
                  #("tools", json.object([#("listChanged", json.bool(False))])),
                ]),
              ),
              #(
                "serverInfo",
                json.object([
                  #("name", json.string("crushling-slack")),
                  #("version", json.string("0.1.0")),
                ]),
              ),
              #(
                "instructions",
                json.string(case notes {
                  "" -> instructions
                  notes -> instructions <> "\n\n" <> notes
                }),
              ),
            ]),
          )
        }
        "ping" -> ok_reply(id, json.object([]))
        "tools/list" ->
          ok_reply(
            id,
            json.object([
              #(
                "tools",
                json.array(tools, fn(tool) {
                  json.object([
                    #("name", json.string(tool.name)),
                    #("description", json.string(tool.description)),
                    #("inputSchema", tool.input_schema),
                  ])
                }),
              ),
            ]),
          )
        "tools/call" -> {
          let request = {
            use name <- decode.field("name", decode.string)
            use arguments <- decode.optional_field(
              "arguments",
              dynamic.properties([]),
              decode.dynamic,
            )
            decode.success(#(name, arguments))
          }
          case decode.run(params, request) {
            Error(_) -> error_reply(id, -32_602, "tools/call needs a name")
            Ok(#(name, arguments)) ->
              case list.any(tools, fn(tool) { tool.name == name }) {
                False -> error_reply(id, -32_602, "no tool named " <> name)
                True -> {
                  let #(text, failed) = case call(key, name, arguments) {
                    Ok(text) -> #(text, False)
                    Error(reason) -> #(reason, True)
                  }
                  ok_reply(
                    id,
                    json.object([
                      #(
                        "content",
                        json.preprocessed_array([
                          json.object([
                            #("type", json.string("text")),
                            #("text", json.string(text)),
                          ]),
                        ]),
                      ),
                      #("isError", json.bool(failed)),
                    ]),
                  )
                }
              }
          }
        }
        method -> error_reply(id, -32_601, "unknown method " <> method)
      })
  }
}

fn ok_reply(id: Json, result: Json) -> String {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", id),
    #("result", result),
  ])
  |> json.to_string
}

fn error_reply(id: Json, code: Int, message: String) -> String {
  json.object([
    #("jsonrpc", json.string("2.0")),
    #("id", id),
    #(
      "error",
      json.object([
        #("code", json.int(code)),
        #("message", json.string(message)),
      ]),
    ),
  ])
  |> json.to_string
}

/// Whether a request carries the thread's token.
pub fn authorized(secret: String, key: String, header: String) -> Bool {
  bearer.authorized(secret, bearer.Mcp, key, header)
}

const max_body = 1_000_000

/// The route that serves the tools at `/mcp/<key>`.
pub fn route(
  secret: String,
  tools: List(Tool),
  call: Call,
) -> sandbox_http.Route {
  route_with(secret, tools, call, "")
}

/// `route`, with `notes` added to the instructions the agent gets.
pub fn route_with(
  secret: String,
  tools: List(Tool),
  call: Call,
  notes: String,
) -> sandbox_http.Route {
  fn(req: Request(mist.Connection)) {
    case request.path_segments(req) {
      ["mcp", key] -> Some(serve(req, key, secret, tools, call, notes))
      _ -> None
    }
  }
}

fn serve(
  req: Request(mist.Connection),
  key: String,
  secret: String,
  tools: List(Tool),
  call: Call,
  notes: String,
) -> Response(mist.ResponseData) {
  let reply = sandbox_http.reply
  let auth = request.get_header(req, "authorization") |> result.unwrap("")
  case authorized(secret, key, auth), req.method {
    False, _ -> reply(401, "")
    True, http.Post ->
      case mist.read_body(req, max_body) {
        Error(_) -> reply(413, "")
        Ok(req) ->
          case bit_array.to_string(req.body) {
            Error(Nil) -> reply(400, "")
            Ok(body) ->
              case respond_with(body, key, tools, call, notes) {
                None -> reply(202, "")
                Some(json) ->
                  reply(200, json)
                  |> response.set_header("content-type", "application/json")
              }
          }
      }
    // No server-initiated stream.
    True, http.Get -> reply(405, "") |> response.set_header("allow", "POST")
    True, http.Delete -> reply(200, "")
    True, _ -> reply(405, "")
  }
}
