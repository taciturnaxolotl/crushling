//// GitHub through the bridge: the route against a fake GitHub, the thread
//// tokens, the sandbox's git settings, and which API writes go through.

import crushling/github/broker.{
  Anonymous, AsApp, AsPerson, Connect, Install, Read, Unavailable, Unlock, Write,
}
import crushling/github/repo
import crushling/github/route
import crushling/gun
import crushling/relay
import crushling/sandbox_http
import crushling/sys
import crushling/token
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request.{type Request}
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist

const secret = "test-secret"

/// Connected as ghu_a.
const connected = "T1-C1-1.0"

/// Not connected.
const anonymous = "T1-C2-1.0"

/// The token lookup fails.
const broken = "T1-C3-1.0"

/// Not connected, but connects (as ghu_late) when asked.
const late = "T1-C4-1.0"

/// Connected as ghu_d, and denies writes when asked.
const denying = "T1-C6-1.0"

// Tokens --------------------------------------------------------------------

pub fn bound_tokens_name_their_thread_test() {
  let bound = token.bound(secret, token.GitHub, "T1-C1-1795.000100")
  let assert Ok("T1-C1-1795.000100") = token.opened(secret, token.GitHub, bound)
  // Not for another purpose, another secret, or with the key swapped.
  let assert Error(Nil) = token.opened(secret, token.Proxy, bound)
  let assert Error(Nil) = token.opened("other", token.GitHub, bound)
  let mac = token.mint(secret, token.GitHub, "T1-C1-1795.000100")
  let assert Error(Nil) =
    token.opened(secret, token.GitHub, "T1-C9-1795.000100." <> mac)
  let assert Error(Nil) = token.opened(secret, token.GitHub, mac)
  let assert Error(Nil) = token.opened(secret, token.GitHub, "")
}

/// A sandbox started again gets a token its earlier copies can't stand in
/// for.
pub fn epoch_tokens_test() {
  let key = "T1-C5-1.0"
  let at = fn(epoch) { token.bound_at(secret, token.GitHub, key, epoch) }
  let assert Ok(#("T1-C5-1.0", Some(2))) =
    token.opened_at(secret, token.GitHub, at(2))
  let assert Ok(#("T1-C1-1795.000100", None)) =
    token.opened_at(
      secret,
      token.GitHub,
      token.bound(secret, token.GitHub, "T1-C1-1795.000100"),
    )
  // The epoch is signed.
  let assert Error(Nil) =
    token.opened_at(secret, token.GitHub, string.replace(at(2), "@2.", "@3."))
  let s = setup()
  let path = "/git/octo/public/info/refs?service=git-upload-pack"
  let get = fn(bound) {
    ask(s, http.Get, path, [#("authorization", "Bearer " <> bound)], <<>>)
  }
  let assert 200 = get(at(2)).status
  let _ = arrived(s)
  let assert 401 = get(at(1)).status
  let assert 401 = get(token.bound(secret, token.GitHub, key)).status
  let assert True = nothing_arrived(s)
  let assert True =
    list.contains(
      route.env_at("http://b", secret, key, 2),
      "GH_TOKEN=" <> at(2),
    )
}

pub fn sandbox_env_test() {
  let env = route.env("http://172.30.0.1:7469", secret, connected)
  let bound = token.bound(secret, token.GitHub, connected)
  let assert True = list.contains(env, "GH_TOKEN=" <> bound)
  // Not GIT_CONFIG_COUNT: crush's shell replaces that with its own.
  let assert False =
    list.any(env, fn(pair) { string.starts_with(pair, "GIT_CONFIG_COUNT=") })
  let assert Ok("GIT_CONFIG_PARAMETERS=" <> params) =
    list.find(env, fn(pair) {
      string.starts_with(pair, "GIT_CONFIG_PARAMETERS=")
    })
  let base = "url.http://172.30.0.1:7469/git/.insteadOf"
  let assert True =
    string.contains(params, "'" <> base <> "'='https://github.com/'")
  let assert True =
    string.contains(params, "'" <> base <> "'='git@github.com:'")
  let assert True =
    string.contains(
      params,
      "'http.http://172.30.0.1:7469/git/.extraHeader'='Authorization: Bearer "
        <> bound
        <> "'",
    )
}

// The route against a fake GitHub ---------------------------------------------

type Arrival {
  Arrival(
    method: http.Method,
    path: String,
    headers: List(#(String, String)),
    body: BitArray,
  )
}

const big = 5_000_000

/// What's true at the fake GitHub, changed as the test goes.
type Flags =
  Subject(#(String, Subject(Bool)))

fn flags() -> #(Flags, fn(String) -> Nil) {
  let ready = process.new_subject()
  process.spawn(fn() {
    let asks = process.new_subject()
    let sets = process.new_subject()
    process.send(ready, #(asks, sets))
    flags_loop(asks, sets, [])
  })
  let assert Ok(#(asks, sets)) = process.receive(ready, 1000)
  #(asks, fn(flag) { process.send(sets, flag) })
}

fn flags_loop(
  asks: Subject(#(String, Subject(Bool))),
  sets: Subject(String),
  set: List(String),
) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(asks, fn(ask) { Ok(ask) })
    |> process.select_map(sets, Error)
  case process.selector_receive_forever(selector) {
    Ok(#(flag, reply)) -> {
      process.send(reply, list.contains(set, flag))
      flags_loop(asks, sets, set)
    }
    Error(flag) -> flags_loop(asks, sets, [flag, ..set])
  }
}

fn has(flags: Flags, flag: String) -> Bool {
  process.call(flags, 1000, fn(reply) { #(flag, reply) })
}

/// A GitHub that answers by path and says what it was asked.
/// `octo/elsewhere` reads only once the app is installed there.
fn fake_github(arrivals: Subject(Arrival), flags: Flags) -> Int {
  serve(fn(req: Request(mist.Connection)) {
    let body = case mist.read_body(req, 10_000_000) {
      Ok(req) -> req.body
      Error(_) -> <<>>
    }
    let path =
      req.path <> option.map(req.query, fn(q) { "?" <> q }) |> option.unwrap("")
    process.send(arrivals, Arrival(req.method, path, req.headers, body))
    let authed = request.get_header(req, "authorization") |> result.is_ok
    let #(status, headers, text) = case req.path, authed {
      "/octo/public/info/refs", _ -> #(200, [], "refs")
      "/octo/private/info/refs", True -> #(200, [], "refs")
      "/octo/private/info/refs", False -> #(401, [], "no")
      "/octo/gone/info/refs", _ -> #(404, [], "no")
      "/octo/private/git-receive-pack", True -> #(200, [], "pushed")
      "/octo/private/git-receive-pack", False -> #(401, [], "no")
      "/octo/elsewhere/info/refs", True ->
        case has(flags, "installed") {
          True -> #(200, [], "refs")
          False -> #(404, [], "no")
        }
      "/octo/moved/info/refs", _ -> #(
        301,
        [#("location", "https://github.com/octo/new/info/refs")],
        "",
      )
      "/octo/public/git-upload-pack", _ -> #(200, [], string.repeat("p", big))
      "/repos/octo/public", _ -> #(200, [], "{\"name\":\"public\"}")
      "/repos/octo/private", True -> #(200, [], "{\"name\":\"private\"}")
      "/repos/octo/private", False -> #(404, [], "{\"message\":\"Not Found\"}")
      "/graphql", True -> #(200, [], "{\"data\":{}}")
      "/graphql", False -> #(401, [], "{\"message\":\"no\"}")
      "/repos/octo/public/issues", True -> #(201, [], "{\"number\":7}")
      _, _ -> #(404, [], "")
    }
    list.fold(headers, response.new(status), fn(resp, header) {
      response.set_header(resp, header.0, header.1)
    })
    |> response.set_body(mist.Bytes(bytes_tree.from_string(text)))
  })
}

fn serve(
  handler: fn(Request(mist.Connection)) -> response.Response(mist.ResponseData),
) -> Int {
  let port = process.new_subject()
  let assert Ok(_) =
    mist.new(handler)
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(p, _, _) { process.send(port, p) })
    |> mist.start
  let assert Ok(port) = process.receive(port, 5000)
  port
}

type Setup {
  Setup(bridge: Int, arrivals: Subject(Arrival), nudged: Subject(String))
}

/// The person of thread `late` connects when asked, and `octo/elsewhere`
/// gets the app once someone is asked to add it there.
fn setup() -> Setup {
  let arrivals = process.new_subject()
  let nudged = process.new_subject()
  let #(flags, set) = flags()
  let github = relay.Upstream("127.0.0.1", fake_github(arrivals, flags), False)
  let handler =
    route.route(
      route.Setup(
        secret:,
        access: fn(key) { access(key, flags, set, nudged) },
        web: github,
        api: github,
        bridge_url: "http://172.30.0.1:7469",
        wait_ms: 1000,
        epoch: fn(key) {
          case key {
            "T1-C5-1.0" -> Some(2)
            _ -> None
          }
        },
      ),
    )
  let bridge =
    serve(fn(req) {
      handler(req) |> option.unwrap(sandbox_http.reply(404, "not mine"))
    })
  Setup(bridge:, arrivals:, nudged:)
}

/// What each test thread can get: a stand-in for its workspace's broker.
fn access(
  key: String,
  flags: Flags,
  set: fn(String) -> Nil,
  nudged: Subject(String),
) -> Result(broker.Access, String) {
  let person = fn() {
    case key {
      "T1-C1-1.0" -> Some("ghu_a")
      "T1-C6-1.0" -> Some("ghu_d")
      "T1-C4-1.0" ->
        case has(flags, "connected") {
          True -> Some("ghu_late")
          False -> None
        }
      _ -> None
    }
  }
  let installed = fn(target) {
    case repo.key(target) {
      "octo/elsewhere" -> has(flags, "installed")
      "octo/never" -> False
      _ -> True
    }
  }
  // Writes are unlocked once asked, except in the thread that denies them.
  let unlocked = fn() { key != denying && has(flags, "unlocked") }
  case key {
    "T1-C3-1.0" -> Error("store down")
    _ ->
      Ok(broker.Access(
        credential: fn(target, purpose) {
          case person(), purpose, target {
            Some(token), Write, _ ->
              case unlocked() {
                True -> Ok(AsPerson("someone", token))
                False -> Error(Unlock(target, "U1"))
              }
            Some(token), _, _ -> Ok(AsPerson("someone", token))
            // The app's token is only for the public repo.
            None, Read, Some(target) ->
              case repo.key(target) {
                "octo/public" -> Ok(AsApp("ghs_app"))
                _ -> Ok(Anonymous)
              }
            None, Read, None -> Ok(Anonymous)
            None, _, _ -> Error(Connect(target))
          }
        },
        refused: fn(credential, target) {
          case credential, target {
            AsPerson(..), Some(target) ->
              case installed(target) {
                False -> Some(Install(target))
                True -> None
              }
            AsPerson(..), None -> None
            _, _ -> Some(Connect(target))
          }
        },
        ask: fn(need) {
          process.send(nudged, describe(need))
          case key, need {
            "T1-C4-1.0", Connect(..) -> set("connected")
            "T1-C6-1.0", Unlock(..) -> Nil
            _, Unlock(..) -> set("unlocked")
            _, Install(target) ->
              case repo.name(target) == elsewhere_name {
                True -> set("installed")
                False -> Nil
              }
            _, _ -> Nil
          }
        },
        await: fn(need, ms) {
          let met = fn() {
            case need {
              Connect(..) -> person() != None
              Install(target) -> installed(target)
              // A refusal wakes the wait too.
              Unlock(..) -> key == denying || unlocked()
              Unavailable(..) -> False
            }
          }
          eventually(met, sys.monotonic_ms() + ms)
        },
      ))
  }
}

fn eventually(met: fn() -> Bool, until: Int) -> Bool {
  case met(), sys.monotonic_ms() > until {
    True, _ -> True
    False, True -> False
    False, False -> {
      process.sleep(20)
      eventually(met, until)
    }
  }
}

const elsewhere_name = "elsewhere"

fn describe(need: broker.Need) -> String {
  case need {
    Connect(Some(target)) -> "connect:" <> repo.full(target)
    Connect(None) -> "connect"
    Install(target) -> "install:" <> repo.full(target)
    Unlock(..) -> "unlock"
    Unavailable(..) -> "unavailable"
  }
}

/// Each request from a process of its own, so gun's messages about the
/// connection don't outlive it in the test's mailbox.
fn ask(
  setup: Setup,
  method: http.Method,
  path: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> gun.Response {
  let done = process.new_subject()
  process.spawn(fn() {
    let assert Ok(conn) =
      gun.connect_tcp("127.0.0.1", setup.bridge, False, 2000)
    let assert Ok(resp) = gun.request(conn, method, path, headers, body, 10_000)
    gun.close(conn)
    process.send(done, resp)
  })
  let assert Ok(resp) = process.receive(done, 15_000)
  resp
}

fn as_thread(key: String) -> #(String, String) {
  #("authorization", "Bearer " <> token.bound(secret, token.GitHub, key))
}

fn git_get(setup: Setup, key: String, path: String) -> gun.Response {
  ask(setup, http.Get, path, [as_thread(key)], <<>>)
}

fn api_get(setup: Setup, key: String, path: String) -> gun.Response {
  // gh sends its token as `token`, to api.github.com.
  ask(
    setup,
    http.Get,
    path,
    [
      #("host", "api.github.com"),
      #("authorization", "token " <> token.bound(secret, token.GitHub, key)),
    ],
    <<>>,
  )
}

fn arrived(setup: Setup) -> Arrival {
  let assert Ok(arrival) = process.receive(setup.arrivals, 2000)
  arrival
}

fn nothing_arrived(setup: Setup) -> Bool {
  process.receive(setup.arrivals, 200) == Error(Nil)
}

fn header(arrival: Arrival, name: String) -> Result(String, Nil) {
  list.key_find(arrival.headers, name)
}

fn text(resp: gun.Response) -> String {
  bit_array.to_string(resp.body) |> result.unwrap("")
}

pub fn git_fetches_as_the_person_test() {
  let s = setup()
  let resp =
    git_get(s, connected, "/git/octo/private/info/refs?service=git-upload-pack")
  let assert 200 = resp.status
  let assert "refs" = text(resp)
  let arrival = arrived(s)
  let assert "/octo/private/info/refs?service=git-upload-pack" = arrival.path
  // The person's token, as git sends one; never the thread's.
  let basic = bit_array.base64_encode(<<"x-access-token:ghu_a":utf8>>, True)
  let assert Ok(auth) = header(arrival, "authorization")
  let assert True = auth == "Basic " <> basic
}

pub fn git_without_a_connection_reads_public_repos_test() {
  let s = setup()
  let resp =
    git_get(s, anonymous, "/git/octo/public/info/refs?service=git-upload-pack")
  let assert 200 = resp.status
  // With the app's token, not the person's.
  let basic = bit_array.base64_encode(<<"x-access-token:ghs_app":utf8>>, True)
  let assert Ok(auth) = header(arrived(s), "authorization")
  let assert True = auth == "Basic " <> basic
  let assert Error(Nil) = process.receive(s.nudged, 50)
  // A private one is answered in words git shows, saying what to do.
  let resp =
    git_get(s, anonymous, "/git/octo/private/info/refs?service=git-upload-pack")
  let assert 403 = resp.status
  let assert Ok("text/plain" <> _) = list.key_find(resp.headers, "content-type")
  let assert True = string.contains(text(resp), "octo/private isn't public")
  let assert True = string.contains(text(resp), "asked them in this thread")
  // They were asked, for that repo, before the answer.
  let assert Ok("connect:octo/private") = process.receive(s.nudged, 0)
  let assert Error(Nil) = header(arrived(s), "authorization")
  // Connected, the app installed, and no such repo: GitHub's own answer,
  // not a guess about installing.
  let resp =
    git_get(
      s,
      connected,
      "/git/octo/gone.git/info/refs?service=git-upload-pack",
    )
  let assert 404 = resp.status
  let assert False = string.contains(text(resp), "crushling")
  // Someone connected isn't asked to connect.
  let assert Error(Nil) = process.receive(s.nudged, 100)
}

/// A repo that doesn't exist, on an account where the app is installed on
/// every repo, is just missing: nobody is asked to install anything, and
/// the read doesn't wait.
pub fn a_missing_repo_asks_for_nothing_test() {
  let s = setup()
  let started = sys.monotonic_ms()
  let resp = api_get(s, connected, "/repos/octo/gone/branches")
  let assert 404 = resp.status
  let assert True = sys.monotonic_ms() - started < 500
  let assert Error(Nil) = process.receive(s.nudged, 0)
}

/// A read that needs the person's connection waits for it, then goes
/// through as them: the agent sees one command that succeeded.
pub fn a_read_waits_for_the_connection_test() {
  let s = setup()
  let resp =
    git_get(s, late, "/git/octo/private/info/refs?service=git-upload-pack")
  let assert 200 = resp.status
  let assert "refs" = text(resp)
  let assert Error(Nil) = header(arrived(s), "authorization")
  let basic = bit_array.base64_encode(<<"x-access-token:ghu_late":utf8>>, True)
  let assert Ok(auth) = header(arrived(s), "authorization")
  let assert True = auth == "Basic " <> basic
  let assert Ok("connect:octo/private") = process.receive(s.nudged, 0)
  // Connected now, the next read goes straight through as them.
  let resp =
    ask(
      s,
      http.Post,
      "/graphql",
      [
        #("host", "api.github.com"),
        #("authorization", "token " <> token.bound(secret, token.GitHub, late)),
      ],
      <<"{\"query\":\"{ viewer { login } }\"}">>,
    )
  let assert 200 = resp.status
  let again = arrived(s)
  let assert Ok("Bearer ghu_late") = header(again, "authorization")
  let assert True = again.body == <<"{\"query\":\"{ viewer { login } }\"}">>
  let assert Error(Nil) = process.receive(s.nudged, 0)
}

/// A GraphQL read that waits for the connection is sent again, body and
/// all.
pub fn a_resent_read_keeps_its_body_test() {
  let s = setup()
  let body = <<"{\"query\":\"{ viewer { login } }\"}">>
  let resp =
    ask(
      s,
      http.Post,
      "/graphql",
      [
        #("host", "api.github.com"),
        #("authorization", "token " <> token.bound(secret, token.GitHub, late)),
      ],
      body,
    )
  let assert 200 = resp.status
  let assert Error(Nil) = header(arrived(s), "authorization")
  let again = arrived(s)
  let assert Ok("Bearer ghu_late") = header(again, "authorization")
  let assert True = again.body == body
  let assert Ok("connect") = process.receive(s.nudged, 0)
}

/// Connected, but the app isn't on the repo's account: they're asked to
/// add it, and the read waits, then goes through.
pub fn a_read_waits_for_the_app_test() {
  let s = setup()
  let resp =
    git_get(
      s,
      connected,
      "/git/octo/elsewhere/info/refs?service=git-upload-pack",
    )
  let assert 200 = resp.status
  let assert Ok("install:octo/elsewhere") = process.receive(s.nudged, 0)
  // Where it never comes, the agent is told why.
  let resp =
    git_get(s, connected, "/git/octo/never/info/refs?service=git-upload-pack")
  let assert 403 = resp.status
  let assert True =
    string.contains(text(resp), "GitHub App isn't installed on octo")
  let assert Ok("install:octo/never") = process.receive(s.nudged, 0)
}

pub fn git_streams_a_fetch_test() {
  let s = setup()
  let body = <<"0032want 0123456789012345678901234567890123456789\n":utf8>>
  let resp =
    ask(
      s,
      http.Post,
      "/git/octo/public/git-upload-pack",
      [
        as_thread(connected),
        #("content-type", "application/x-git-upload-pack-request"),
        #("git-protocol", "version=2"),
        #("cookie", "nope"),
      ],
      body,
    )
  let assert 200 = resp.status
  let assert True = bit_array.byte_size(resp.body) == big
  let arrival = arrived(s)
  let assert True = arrival.body == body
  let assert Ok("version=2") = header(arrival, "git-protocol")
  let assert Error(Nil) = header(arrival, "cookie")
}

/// A receive-pack request: its commands, a flush, then the pack.
fn push_body(commands: List(String)) -> BitArray {
  let lines =
    list.index_map(commands, fn(command, i) {
      let line = case i {
        0 -> command <> "\u{0} report-status side-band-64k\n"
        _ -> command <> "\n"
      }
      let length = string.byte_size(line) + 4
      string.pad_start(int.to_base16(length), 4, "0")
      |> string.lowercase
      <> line
    })
  bit_array.from_string(string.concat(lines) <> "0000PACK....")
}

const old = "1111111111111111111111111111111111111111"

const new = "2222222222222222222222222222222222222222"

const none = "0000000000000000000000000000000000000000"

pub fn pushable_test() {
  let assert Ok(Nil) =
    route.pushable(
      push_body([old <> " " <> new <> " refs/heads/crushling/fix"]),
    )
  // A new branch, and a force push, are both fine.
  let assert Ok(Nil) =
    route.pushable(
      push_body([
        none <> " " <> new <> " refs/heads/crushling/a",
        old <> " " <> new <> " refs/heads/crushling/b/c",
      ]),
    )
  let assert Error(why) =
    route.pushable(push_body([old <> " " <> new <> " refs/heads/main"]))
  let assert True = string.contains(why, "refs/heads/main")
  let assert True = string.contains(why, "HEAD:crushling/")
  // One bad ref refuses the whole push.
  let assert Error(_) =
    route.pushable(
      push_body([
        old <> " " <> new <> " refs/heads/crushling/ok",
        old <> " " <> new <> " refs/tags/v1",
      ]),
    )
  let assert Error(why) =
    route.pushable(push_body([old <> " " <> none <> " refs/heads/crushling/x"]))
  let assert True = string.contains(why, "deleting")
  let assert Error(_) =
    route.pushable(push_body([old <> " " <> new <> " refs/heads/crushling/"]))
  let assert Error(_) =
    route.pushable(push_body([old <> " " <> new <> " refs/heads/crushlingx"]))
  let assert Error(_) = route.pushable(<<"garbage">>)
  let assert Error(_) = route.pushable(<<"0000">>)
}

pub fn pushes_go_as_the_person_test() {
  let s = setup()
  // The ref advertisement, then the push.
  let resp =
    git_get(
      s,
      connected,
      "/git/octo/private/info/refs?service=git-receive-pack",
    )
  let assert 200 = resp.status
  let _ = arrived(s)
  let body = push_body([old <> " " <> new <> " refs/heads/crushling/fix"])
  let resp =
    ask(
      s,
      http.Post,
      "/git/octo/private/git-receive-pack",
      [
        as_thread(connected),
        #("content-type", "application/x-git-receive-pack-request"),
      ],
      body,
    )
  let assert 200 = resp.status
  let assert "pushed" = text(resp)
  let arrival = arrived(s)
  let assert True = arrival.body == body
  let basic = bit_array.base64_encode(<<"x-access-token:ghu_a":utf8>>, True)
  let assert Ok(auth) = header(arrival, "authorization")
  let assert True = auth == "Basic " <> basic
}

pub fn pushes_elsewhere_never_reach_github_test() {
  let s = setup()
  let resp =
    ask(
      s,
      http.Post,
      "/git/octo/private/git-receive-pack",
      [as_thread(connected)],
      push_body([old <> " " <> new <> " refs/heads/main"]),
    )
  let assert 403 = resp.status
  let assert True = string.contains(text(resp), "crushling/")
  let assert True = nothing_arrived(s)
  // The fence comes before anyone's token is looked up.
  let resp =
    ask(
      s,
      http.Post,
      "/git/octo/private/git-receive-pack",
      [as_thread(broken)],
      push_body([old <> " " <> new <> " refs/heads/main"]),
    )
  let assert 403 = resp.status
}

/// Without a connection, a push waits for one rather than going to GitHub
/// with the app's token or none.
pub fn pushes_wait_for_the_connection_test() {
  let s = setup()
  let body = push_body([old <> " " <> new <> " refs/heads/crushling/fix"])
  let resp =
    ask(
      s,
      http.Post,
      "/git/octo/private/git-receive-pack",
      [as_thread(late)],
      body,
    )
  let assert 200 = resp.status
  // Nothing goes to GitHub until they connect.
  let again = arrived(s)
  let basic = bit_array.base64_encode(<<"x-access-token:ghu_late":utf8>>, True)
  let assert Ok(auth) = header(again, "authorization")
  let assert True = auth == "Basic " <> basic
  let assert True = nothing_arrived(s)
  let assert Ok("connect:octo/private") = process.receive(s.nudged, 0)
}

pub fn lfs_and_odd_paths_are_refused_test() {
  let s = setup()
  let resp = git_get(s, connected, "/git/octo/public/info/lfs/objects/batch")
  let assert 404 = resp.status
  let resp =
    git_get(s, connected, "/git/../etc/info/refs?service=git-upload-pack")
  let assert True = resp.status >= 400
  let assert True = nothing_arrived(s)
}

pub fn git_redirects_stay_on_the_bridge_test() {
  let s = setup()
  let resp =
    git_get(s, connected, "/git/octo/moved/info/refs?service=git-upload-pack")
  let assert 301 = resp.status
  let assert Ok("http://172.30.0.1:7469/git/octo/new/info/refs") =
    list.key_find(resp.headers, "location")
}

pub fn only_thread_tokens_get_through_test() {
  let s = setup()
  let path = "/git/octo/public/info/refs?service=git-upload-pack"
  let assert 401 = ask(s, http.Get, path, [], <<>>).status
  let assert 401 =
    ask(s, http.Get, path, [#("authorization", "Bearer ghu_real")], <<>>).status
  let proxy_token = token.mint(secret, token.Proxy, connected)
  let assert 401 =
    ask(
      s,
      http.Get,
      path,
      [#("authorization", "Bearer " <> connected <> "." <> proxy_token)],
      <<>>,
    ).status
  // git with the token as a password works too.
  let basic =
    bit_array.base64_encode(
      bit_array.from_string(
        "x:" <> token.bound(secret, token.GitHub, connected),
      ),
      True,
    )
  let assert 200 =
    ask(s, http.Get, path, [#("authorization", "Basic " <> basic)], <<>>).status
  let _ = arrived(s)
  // A lookup that fails says so, without reaching GitHub.
  let assert 503 = git_get(s, broken, path).status
  let assert True = nothing_arrived(s)
  // Other hosts and paths are someone else's.
  let assert 404 = ask(s, http.Get, "/repos/octo/public", [], <<>>).status
}

pub fn the_api_reads_as_the_person_test() {
  let s = setup()
  let resp = api_get(s, connected, "/repos/octo/private?per_page=1")
  let assert 200 = resp.status
  let arrival = arrived(s)
  let assert "/repos/octo/private?per_page=1" = arrival.path
  let assert Ok("Bearer ghu_a") = header(arrival, "authorization")
  // Without a connection, public repos read with the app's token, other
  // paths with none, and the rest says what to do.
  let assert 200 = api_get(s, anonymous, "/repos/octo/public").status
  let assert Ok("Bearer ghs_app") = header(arrived(s), "authorization")
  let _ = api_get(s, anonymous, "/search/code?q=secret")
  let assert Error(Nil) = header(arrived(s), "authorization")
  let assert Ok("connect") = process.receive(s.nudged, 0)
  let resp = api_get(s, anonymous, "/repos/octo/private")
  let assert Error(Nil) = header(arrived(s), "authorization")
  let assert 404 = resp.status
  let assert True = string.contains(text(resp), "hasn't connected")
  let assert Ok("connect:octo/private") = process.receive(s.nudged, 1000)
}

/// `gh`, from thread `key`, with a JSON body.
fn gh(
  setup: Setup,
  key: String,
  method: http.Method,
  path: String,
  body: BitArray,
) -> gun.Response {
  ask(
    setup,
    method,
    path,
    [
      #("host", "api.github.com"),
      #("authorization", "token " <> token.bound(secret, token.GitHub, key)),
      #("content-type", "application/json"),
    ],
    body,
  )
}

pub fn the_api_refuses_what_agents_may_not_do_test() {
  let s = setup()
  let gh = fn(method, path, body) { gh(s, connected, method, path, body) }
  let assert 200 =
    gh(http.Post, "/graphql", <<"{\"query\":\"{ viewer { login } }\"}">>).status
  let arrival = arrived(s)
  let assert True = arrival.body == <<"{\"query\":\"{ viewer { login } }\"}">>
  let refused = gh(http.Post, "/graphql", <<"{\"query\":\"mutation { x }\"}">>)
  let assert 403 = refused.status
  let assert True =
    string.contains(text(refused), "doesn't let agents do that on GitHub")
  let merge = <<
    "{\"query\":\"mutation { mergePullRequest(input: {}) { clientMutationId } }\"}",
  >>
  let assert 403 = gh(http.Post, "/graphql", merge).status
  let assert 403 = gh(http.Delete, "/repos/octo/public", <<>>).status
  let assert 403 = gh(http.Patch, "/repos/octo/public", <<"{}">>).status
  let assert 403 = gh(http.Put, "/repos/octo/public/pulls/1/merge", <<>>).status
  let assert 403 = gh(http.Post, "/repos/octo/public/git/refs", <<"{}">>).status
  let assert True = nothing_arrived(s)
  // Nobody was asked to allow any of it.
  let assert Error(Nil) = process.receive(s.nudged, 0)
}

/// A write waits for the person to allow writes in the thread, then goes
/// as them; the next one goes straight through.
pub fn writes_wait_for_the_unlock_test() {
  let s = setup()
  let body = <<"{\"title\":\"flaky\"}">>
  let resp = gh(s, connected, http.Post, "/repos/octo/public/issues", body)
  let assert 201 = resp.status
  let assert Ok("unlock") = process.receive(s.nudged, 0)
  let arrival = arrived(s)
  let assert Ok("Bearer ghu_a") = header(arrival, "authorization")
  let assert True = arrival.body == body
  let comment = <<
    "{\"query\":\"mutation($id: ID!) { addComment(input: {subjectId: $id, body: \\\"hi\\\"}) { clientMutationId } }\"}",
  >>
  let assert 200 = gh(s, connected, http.Post, "/graphql", comment).status
  let assert Ok("Bearer ghu_a") = header(arrived(s), "authorization")
  let assert Error(Nil) = process.receive(s.nudged, 0)
}

/// Denied, a write never reaches GitHub, and the agent is told not to try
/// again; without a connection, a write asks for one first.
pub fn denied_writes_are_refused_test() {
  let s = setup()
  let resp =
    gh(s, denying, http.Post, "/repos/octo/public/issues/3/comments", <<"{}">>)
  let assert 403 = resp.status
  let assert True = string.contains(text(resp), "denied GitHub writes")
  let assert Ok("unlock") = process.receive(s.nudged, 0)
  let assert True = nothing_arrived(s)
  let resp = gh(s, anonymous, http.Post, "/repos/octo/public/issues", <<"{}">>)
  let assert 403 = resp.status
  let assert True = string.contains(text(resp), "haven't connected")
  let assert Ok("connect:octo/public") = process.receive(s.nudged, 0)
  let assert True = nothing_arrived(s)
}

pub fn writable_test() {
  let w = fn(method, path) {
    route.writable(method, string.split(path, "/") |> list.drop(1))
  }
  let repo = "/repos/octo/hyper"
  let assert True = w(http.Post, repo <> "/issues")
  let assert True = w(http.Patch, repo <> "/issues/12")
  let assert True = w(http.Post, repo <> "/issues/12/comments")
  let assert True = w(http.Patch, repo <> "/issues/comments/99")
  let assert True = w(http.Delete, repo <> "/issues/comments/99")
  let assert True = w(http.Post, repo <> "/issues/12/labels")
  let assert True = w(http.Put, repo <> "/issues/12/labels")
  let assert True = w(http.Delete, repo <> "/issues/12/labels/bug")
  let assert True = w(http.Post, repo <> "/issues/12/assignees")
  let assert True = w(http.Delete, repo <> "/issues/12/assignees")
  let assert True = w(http.Post, repo <> "/issues/12/reactions")
  let assert True = w(http.Post, repo <> "/issues/comments/99/reactions")
  let assert True = w(http.Post, repo <> "/pulls")
  let assert True = w(http.Patch, repo <> "/pulls/4")
  let assert True = w(http.Post, repo <> "/pulls/4/comments")
  let assert True = w(http.Post, repo <> "/pulls/4/reviews")
  let assert True = w(http.Post, repo <> "/pulls/4/reviews/8/events")
  let assert True = w(http.Post, repo <> "/pulls/4/requested_reviewers")
  let assert True = w(http.Delete, repo <> "/pulls/4/requested_reviewers")
  let assert True = w(http.Post, repo <> "/pulls/comments/99/reactions")
  // Wrong methods, and numbers that aren't.
  let assert False = w(http.Delete, repo <> "/issues/12")
  let assert False = w(http.Put, repo <> "/issues")
  let assert False = w(http.Patch, repo <> "/issues/comments")
  let assert False = w(http.Patch, repo <> "/issues/x")
  let assert False = w(http.Patch, repo <> "/issues/012")
  let assert False = w(http.Delete, repo <> "/pulls/4/reviews")
  // Never, unlocked or not.
  let assert False = w(http.Put, repo <> "/pulls/4/merge")
  let assert False = w(http.Post, repo <> "/merges")
  let assert False = w(http.Post, repo <> "/git/refs")
  let assert False = w(http.Patch, repo <> "/git/refs/heads/main")
  let assert False = w(http.Put, repo <> "/contents/README.md")
  let assert False = w(http.Delete, repo)
  let assert False = w(http.Patch, repo)
  let assert False = w(http.Post, repo <> "/hooks")
  let assert False = w(http.Post, repo <> "/keys")
  let assert False = w(http.Put, repo <> "/collaborators/someone")
  let assert False = w(http.Put, repo <> "/actions/secrets/X")
  let assert False = w(http.Post, repo <> "/releases")
  let assert False = w(http.Post, repo <> "/branches/main/rename")
  let assert False = w(http.Post, "/user/repos")
  let assert False = w(http.Post, "/gists")
}

pub fn the_api_refuses_odd_paths_test() {
  let s = setup()
  let assert 400 =
    api_get(s, connected, "/repos/octo/public/contents/%2e%2e/x").status
  let assert 400 = api_get(s, connected, "/repos/octo%2Fpublic/pulls").status
  let assert 400 = api_get(s, connected, "/repos/octo/public/./x").status
  let assert 404 = api_get(s, connected, "/repos/oc~to/public").status
  let assert True = nothing_arrived(s)
}

// Real GitHub, with CRUSHLING_REAL=1 --------------------------------------------

@external(erlang, "real_server_ffi", "enabled")
fn enabled() -> Bool

@external(erlang, "real_server_ffi", "timeout")
fn with_timeout(seconds: Int, body: fn() -> Nil) -> Dynamic

@external(erlang, "proxy_test_ffi", "run")
fn run(
  program: String,
  args: List(String),
  env: List(String),
  cwd: String,
  timeout_ms: Int,
) -> #(Int, String)

@external(erlang, "proxy_test_ffi", "tmp_dir")
fn tmp_dir() -> String

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(a: a) -> Dynamic

pub fn real_github_test_() -> Dynamic {
  case enabled() {
    True -> to_dynamic([with_timeout(120, real_clone)])
    False -> to_dynamic([])
  }
}

/// git clones a public repo through the bridge with only the settings a
/// sandbox gets, and the API answers as api.github.com.
fn real_clone() -> Nil {
  let handler =
    route.route(
      route.Setup(
        secret:,
        access: fn(_) {
          Ok(
            broker.Access(
              credential: fn(_, _) { Ok(Anonymous) },
              refused: fn(_, _) { None },
              ask: fn(_) { Nil },
              await: fn(_, _) { False },
            ),
          )
        },
        web: route.github(),
        api: route.github_api(),
        bridge_url: "http://127.0.0.1:1",
        wait_ms: 0,
        epoch: fn(_) { None },
      ),
    )
  let port =
    serve(fn(req) {
      handler(req) |> option.unwrap(sandbox_http.reply(404, "not mine"))
    })
  let bridge = "http://127.0.0.1:" <> int.to_string(port)
  let dir = tmp_dir()
  let env = [
    "PATH=/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin",
    "HOME=" <> dir,
    "GIT_TERMINAL_PROMPT=0",
    // What crush's shell sets for its gpg wrapper, which must not undo ours.
    "GIT_CONFIG_COUNT=1",
    "GIT_CONFIG_KEY_0=gpg.program",
    "GIT_CONFIG_VALUE_0=/bin/false",
    ..route.env(bridge, secret, anonymous)
  ]
  let #(status, out) =
    run(
      "git",
      [
        "clone", "--depth", "1", "https://github.com/charmbracelet/vhs-action",
        "repo",
      ],
      env,
      dir,
      90_000,
    )
  let assert 0 = status as out
  let #(_, log) =
    run("git", ["-C", "repo", "config", "remote.origin.url"], env, dir, 5000)
  let assert True = string.contains(log, "https://github.com/") as log
  // A private one says what to do.
  let #(status, out) =
    run(
      "git",
      ["ls-remote", "https://github.com/charmbracelet/no-such-repo-crushling"],
      env,
      dir,
      30_000,
    )
  let assert True = status != 0
  let assert True = string.contains(out, "remote: crushling:") as out
  let resp =
    ask(
      Setup(
        bridge: port,
        arrivals: process.new_subject(),
        nudged: process.new_subject(),
      ),
      http.Get,
      "/repos/charmbracelet/crush",
      [
        #("host", "api.github.com"),
        #("user-agent", "crushling-test"),
        #(
          "authorization",
          "token " <> token.bound(secret, token.GitHub, anonymous),
        ),
      ],
      <<>>,
    )
  let assert 200 = resp.status
  let assert True = string.contains(text(resp), "\"full_name\"")
  Nil
}
