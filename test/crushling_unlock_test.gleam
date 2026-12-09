//// Allowing GitHub writes from Slack: a press on the card in a thread,
//// decoded by the router, through the registry to the broker, against a
//// fake Slack.

import crushling/crush/client
import crushling/github
import crushling/github/broker.{AsPerson, Unlock, Write}
import crushling/github/nudge
import crushling/key
import crushling/launcher
import crushling/people
import crushling/registry
import crushling/registry/config as registry_config
import crushling/registry/incoming as msg
import crushling/slack/action_ref
import crushling/slack/router
import crushling/slack/workspace
import crushling/store
import crushling/store/github as accounts
import crushling/store/schema
import crushling/store/teams
import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleam/uri
import mist
import slackline
import slackline/interaction

const test_key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="

fn fresh_store() -> store.Store {
  let assert Ok(key) = store.parse_key(test_key)
  let assert Ok(s) = schema.open(":memory:", key)
  let assert Ok(Nil) =
    teams.put_team(s, teams.Team("T1", "xoxb-T1", "UBOT", None, "", 0, True))
  s
}

/// A Slack Web API that says which method was called, with what body, and
/// answers every post as ts 99.0.
fn fake_slack(calls: Subject(#(String, String))) -> #(String, process.Pid) {
  let port = process.new_subject()
  let assert Ok(started) =
    mist.new(fn(req: request.Request(mist.Connection)) {
      let body = case mist.read_body(req, 1_000_000) {
        Ok(req) -> bit_array.to_string(req.body) |> result.unwrap("")
        Error(_) -> ""
      }
      let params =
        { option.unwrap(req.query, "") <> "&" <> body }
        |> string.replace("+", " ")
      let params = uri.percent_decode(params) |> result.unwrap(params)
      process.send(calls, #(string.replace(req.path, "/api/", ""), params))
      response.new(200)
      |> response.set_header("content-type", "application/json")
      |> response.set_body(
        mist.Bytes(bytes_tree.from_string(
          "{\"ok\":true,\"channel\":\"C1\",\"ts\":\"99.0\"}",
        )),
      )
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(p, _, _) { process.send(port, p) })
    |> mist.start
  let assert Ok(port) = process.receive(port, 5000)
  #("http://127.0.0.1:" <> int.to_string(port) <> "/api", started.pid)
}

/// The next call to `method` within `ms` whose body has `text`.
fn call_with(
  calls: Subject(#(String, String)),
  method: String,
  text: String,
  ms: Int,
) -> Result(String, Nil) {
  case process.receive(calls, ms) {
    Ok(#(m, body)) if m == method ->
      case string.contains(body, text) {
        True -> Ok(body)
        False -> call_with(calls, method, text, ms)
      }
    Ok(_) -> call_with(calls, method, text, ms)
    Error(Nil) -> Error(Nil)
  }
}

/// A registry for U1 and U2 whose agents never finish starting, so its
/// threads stay known and nobody's prompt is theirs.
fn start_registry(s: store.Store, api: String) -> Subject(registry.Message) {
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url(api)
  let github =
    github.Config(client_id: "Iv1.test", client_secret: None, send: fn(_) {
      Ok(response.new(500) |> response.set_body(""))
    })
  let assert Ok(r) =
    registry.start(registry_config.Config(
      launcher: launcher.Launcher(
        launch: fn(_) {
          process.sleep(60_000)
          Error("no agents in this test")
        },
        stop: fn(_) { Ok(Nil) },
        exists: fn(_) { False },
        forget: fn(_) { Ok(Nil) },
        rekey: fn(_, _) { Ok(Nil) },
        run_in_sandbox: None,
      ),
      workspace: workspace(client),
      allowed: people.only(["U1", "U2"]),
      admins: set.new(),
      store: s,
      stranded: set.new(),
      idle_ms: 60_000,
      flush_ms: 50,
      mode: client.Sysadmin,
      tailnet: None,
      stop_backoff_ms: registry.default_stop_backoff_ms,
      root: "/tmp/crushling-unlock-test",
      github: Some(broker.GitHub(github, None)),
      default_model: "prism",
    ))
  r
}

fn workspace(client: slackline.Client) -> workspace.Workspace {
  workspace.new(team: "T1", bot_user: "UBOT", client:, token: "xoxb-test")
}

fn connect_as(s: store.Store, user: String, login: String) -> Nil {
  let tokens = github.Tokens("ghu_" <> login, 0, "", 0)
  let assert Ok(Nil) =
    accounts.put(s, accounts.Account("T1", user, login, tokens, 100))
  Nil
}

/// Thread C/ts working for nobody, with `user` standing in, until it asks
/// for writes as them: its access, and the ask.
fn asking_thread(
  r: Subject(registry.Message),
  b: broker.Broker,
  channel: String,
  user: String,
) -> broker.Access {
  process.send(
    r,
    registry.Received(msg.Incoming(
      channel,
      "1.0",
      "1.0",
      "U1",
      "hi",
      True,
      [],
      "",
    )),
  )
  let key = key.new("T1", channel, "1.0") |> key.to_string
  broker.vouch(b, key, user)
  let assert Ok(access) = wait_for_unlock(b, key, user, 50)
  access.ask(Unlock(None, user))
  access
}

fn wait_for_unlock(
  b: broker.Broker,
  key: String,
  user: String,
  tries: Int,
) -> Result(broker.Access, Nil) {
  let assert Ok(access) = broker.thread(b, key)
  case access.credential(None, Write), tries {
    Error(Unlock(None, named)), _ if named == user -> Ok(access)
    _, 0 -> Error(Nil)
    _, _ -> {
      process.sleep(50)
      wait_for_unlock(b, key, user, tries - 1)
    }
  }
}

/// `user` presses `action_id` on the card asking for writes as `named` in
/// thread C/1.0, as the router hands it to the registry.
fn press(
  r: Subject(registry.Message),
  ws: workspace.Workspace,
  action_id: String,
  user: String,
  channel: String,
  named: String,
) -> Nil {
  let value = action_ref.encode(action_ref.UnlockRef(channel, "1.0", named))
  let payload = "{\"type\":\"block_actions\",
    \"user\":{\"id\":\"" <> user <> "\",\"username\":\"k\",\"team_id\":\"T1\"},
    \"api_app_id\":\"A1\",\"token\":\"x\",\"trigger_id\":\"t\",
    \"team\":{\"id\":\"T1\",\"domain\":\"d\"},
    \"container\":{\"type\":\"message\",\"message_ts\":\"99.0\",\"channel_id\":\"" <> channel <> "\",\"is_ephemeral\":false},
    \"channel\":{\"id\":\"" <> channel <> "\",\"name\":\"c\"},
    \"actions\":[{\"type\":\"button\",\"action_id\":\"" <> action_id <> "\",
      \"block_id\":\"b\",\"action_ts\":\"9.91\",\"value\":\"" <> value <> "\",
      \"text\":{\"type\":\"plain_text\",\"text\":\"Allow\"}}]}"
  let assert Ok(payload) =
    json.parse(payload, interaction.block_actions_payload_decoder())
  let assert Some([action]) = payload.actions
  let assert Ok(message) = router.press(action_id, action, payload, ws)
  process.send(r, message)
}

/// Only the person named on the card may allow writes as them; allowed,
/// they go as them and the card goes. Someone else's press changes nothing.
pub fn allowing_writes_from_the_card_test() {
  let s = fresh_store()
  let calls = process.new_subject()
  let #(api, slack_pid) = fake_slack(calls)
  let r = start_registry(s, api)
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url(api)
  let ws = workspace(client)
  let b = process.call(r, 1000, registry.GitHubBroker)
  connect_as(s, "U1", "one")
  let access = asking_thread(r, b, "C1", "U1")
  let key = key.new("T1", "C1", "1.0") |> key.to_string
  let assert Ok(card) =
    call_with(calls, "chat.postMessage", "Allow GitHub writes?", 3000)
  let assert True = string.contains(card, "<@U1>")
  // U2 may use crushling, but not allow writes as U1.
  press(r, ws, nudge.allow_action, "U2", "C1", "U1")
  let assert Ok(said) =
    call_with(calls, "chat.postEphemeral", "can allow writes", 3000)
  let assert True = string.contains(said, "Only <@U1>")
  let assert True = string.contains(said, "U2")
  let assert True = broker.unlocking(b, key, "U1")
  let assert Error(Unlock(None, "U1")) = access.credential(None, Write)
  // U1 allows: writes go as them, and the card is deleted.
  press(r, ws, nudge.allow_action, "U1", "C1", "U1")
  let assert Ok(deleted) = call_with(calls, "chat.delete", "99.0", 3000)
  let assert True = string.contains(deleted, "C1")
  let assert Ok(AsPerson("one", _)) = access.credential(None, Write)
  let assert False = broker.unlocking(b, key, "U1")
  process.unlink(slack_pid)
  process.kill(slack_pid)
  store.close(s)
}

/// Denied, the waiting write wakes still locked out, and the card goes.
pub fn denying_writes_from_the_card_test() {
  let s = fresh_store()
  let calls = process.new_subject()
  let #(api, slack_pid) = fake_slack(calls)
  let r = start_registry(s, api)
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url(api)
  let ws = workspace(client)
  let b = process.call(r, 1000, registry.GitHubBroker)
  connect_as(s, "U2", "two")
  let access = asking_thread(r, b, "C2", "U2")
  let assert Ok(_) =
    call_with(calls, "chat.postMessage", "Allow GitHub writes?", 3000)
  let woke = process.new_subject()
  process.spawn(fn() {
    process.send(woke, access.await(Unlock(None, "U2"), 5000))
  })
  process.sleep(50)
  press(r, ws, nudge.deny_action, "U2", "C2", "U2")
  let assert Ok(True) = process.receive(woke, 3000)
  let assert Ok(_) = call_with(calls, "chat.delete", "99.0", 3000)
  let assert Error(Unlock(None, "U2")) = access.credential(None, Write)
  process.unlink(slack_pid)
  process.kill(slack_pid)
  store.close(s)
}
