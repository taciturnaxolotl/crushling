//// The credential broker: whose token a request uses, one refresh per
//// person however many ask at once, a refresh GitHub refuses ending the
//// connection, and waiting for a connection by subscription.

import crushling/github
import crushling/github/broker.{
  Anonymous, AsPerson, Connect, OpenPr, Push, Read, Unlock, Write,
}
import crushling/github/connect
import crushling/github/repo
import crushling/slack/workspace
import crushling/store
import crushling/store/github as accounts
import crushling/store/schema
import crushling/store/teams
import crushling/sys
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response
import gleam/list
import gleam/option.{None, Some}
import slackline

const test_key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="

fn fresh_store() -> store.Store {
  let assert Ok(key) = store.parse_key(test_key)
  let assert Ok(s) = schema.open(":memory:", key)
  // GitHub connections belong to workspaces the store has.
  list.each(["T1", "T2"], fn(id) {
    let assert Ok(Nil) =
      teams.put_team(
        s,
        teams.Team(id, "xoxb-" <> id, "UBOT", None, "", 0, True),
      )
  })
  s
}

/// A GitHub that answers each path with `answer`, slowly, telling `seen`.
fn fake(
  seen: Subject(String),
  answer: fn(String) -> #(Int, String),
) -> github.Config {
  github.Config(client_id: "Iv1.test", client_secret: None, send: fn(req) {
    let req: Request(String) = req
    process.send(seen, req.path)
    process.sleep(100)
    let #(status, body) = answer(req.path)
    Ok(response.new(status) |> response.set_body(body))
  })
}

fn start(s: store.Store, config: github.Config) -> broker.Broker {
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url("http://127.0.0.1:1")
  let assert Ok(c) =
    connect.start(connect.Setup(
      workspace: workspace.new(
        team: "T1",
        bot_user: "UBOT",
        client:,
        token: "xoxb-test",
      ),
      store: s,
      github: Some(config),
    ))
  let assert Ok(b) =
    broker.start(broker.Setup(
      store: s,
      team: "T1",
      github: Some(broker.GitHub(config, None)),
      connect: c,
      requester: fn(_) { Ok("U1") },
      ask: fn(_, _) { Nil },
      met: fn(_, _) { Nil },
      install_poll_ms: 20,
    ))
  b
}

fn connect_as(s: store.Store, user: String, tokens: github.Tokens) -> Nil {
  let assert Ok(Nil) =
    accounts.put(s, accounts.Account("T1", user, "octo", tokens, 100))
  Nil
}

fn hyper() -> repo.Repo {
  let assert Ok(found) = repo.parse_path("octo", "hyper")
  found
}

fn drain(seen: Subject(String), found: List(String)) -> List(String) {
  case process.receive(seen, 300) {
    Ok(path) -> drain(seen, [path, ..found])
    Error(Nil) -> list.reverse(found)
  }
}

pub fn fresh_tokens_are_used_as_they_are_test() {
  let s = fresh_store()
  let seen = process.new_subject()
  let b = start(s, fake(seen, fn(_) { #(500, "") }))
  connect_as(s, "U1", github.Tokens("ghu_a", 0, "ghr_r", 0))
  let assert Ok(AsPerson("octo", "ghu_a")) =
    broker.credential(b, "k", "U1", Some(hyper()), Push)
  // Nobody connected: reads go anonymous without the app's key, and
  // pushes and pull requests need a connection.
  let assert Ok(Anonymous) =
    broker.credential(b, "k", "U2", Some(hyper()), Read)
  let assert Error(Connect(Some(_))) =
    broker.credential(b, "k", "U2", Some(hyper()), Push)
  let assert Error(Connect(None)) = broker.credential(b, "k", "", None, OpenPr)
  let assert [] = drain(seen, [])
  store.close(s)
}

pub fn a_refresh_happens_once_for_everyone_waiting_test() {
  let s = fresh_store()
  let seen = process.new_subject()
  let b =
    start(
      s,
      fake(seen, fn(_) {
        #(
          200,
          "{\"access_token\":\"ghu_new\",\"expires_in\":28800,\"refresh_token\":\"ghr_new\",\"refresh_token_expires_in\":15897600}",
        )
      }),
    )
  let now = sys.now()
  connect_as(s, "U1", github.Tokens("ghu_old", now + 10, "ghr_r", now + 9999))
  let answers = process.new_subject()
  list.each([1, 2, 3, 4, 5], fn(_) {
    process.spawn(fn() {
      process.send(
        answers,
        broker.credential(b, "k", "U1", Some(hyper()), Read),
      )
    })
  })
  list.each([1, 2, 3, 4, 5], fn(_) {
    let assert Ok(Ok(AsPerson("octo", "ghu_new"))) =
      process.receive(answers, 5000)
  })
  let assert ["/login/oauth/access_token"] = drain(seen, [])
  let assert Ok(Some(account)) = accounts.get(s, "T1", "U1")
  let assert "ghr_new" = account.tokens.refresh
  store.close(s)
}

pub fn a_refused_refresh_ends_the_connection_test() {
  let s = fresh_store()
  let seen = process.new_subject()
  let b =
    start(s, fake(seen, fn(_) { #(200, "{\"error\":\"bad_refresh_token\"}") }))
  let now = sys.now()
  connect_as(s, "U1", github.Tokens("ghu_old", now + 10, "ghr_r", now + 9999))
  let assert Ok(Anonymous) =
    broker.credential(b, "k", "U1", Some(hyper()), Read)
  let assert Ok(None) = accounts.get(s, "T1", "U1")
  // A refresh token past its time isn't even tried.
  connect_as(s, "U2", github.Tokens("ghu_old", now - 10, "ghr_r", now - 5))
  let _ = drain(seen, [])
  let assert Error(Connect(_)) =
    broker.credential(b, "k", "U2", Some(hyper()), Push)
  let assert [] = drain(seen, [])
  let assert Ok(None) = accounts.get(s, "T1", "U2")
  store.close(s)
}

/// A refresh that lands after the person reconnected doesn't overwrite the
/// new connection.
pub fn a_late_refresh_keeps_a_newer_connection_test() {
  let s = fresh_store()
  let now = sys.now()
  connect_as(s, "U1", github.Tokens("ghu_old", now + 10, "ghr_r", now + 9999))
  let assert Ok(Nil) =
    accounts.put(
      s,
      accounts.Account(
        "T1",
        "U1",
        "octo",
        github.Tokens("ghu_b", 0, "", 0),
        200,
      ),
    )
  let assert Ok(False) =
    accounts.replace_tokens(
      s,
      "T1",
      "U1",
      100,
      github.Tokens("ghu_x", 0, "", 0),
    )
  let assert Ok(Nil) = accounts.delete_connection(s, "T1", "U1", 100)
  let assert Ok(Some(accounts.Account(
    tokens: github.Tokens(access: "ghu_b", ..),
    ..,
  ))) = accounts.get(s, "T1", "U1")
  store.close(s)
}

const code_body =
  "{\"device_code\":\"dc\",\"user_code\":\"ABCD-1234\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":900,\"interval\":0}"

const granted_body =
  "{\"access_token\":\"ghu_a\",\"expires_in\":28800,\"refresh_token\":\"ghr_r\",\"refresh_token_expires_in\":15897600}"

/// Someone waiting for a connection is told when it's made, not left to
/// look.
pub fn waiting_for_a_connection_is_told_test() {
  let s = fresh_store()
  let seen = process.new_subject()
  let config =
    fake(seen, fn(path) {
      case path {
        "/login/device/code" -> #(200, code_body)
        "/login/oauth/access_token" -> #(200, granted_body)
        _ -> #(200, "{\"login\":\"octo\"}")
      }
    })
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url("http://127.0.0.1:1")
  let assert Ok(c) =
    connect.start(connect.Setup(
      workspace: workspace.new(
        team: "T1",
        bot_user: "UBOT",
        client:,
        token: "xoxb-test",
      ),
      store: s,
      github: Some(config),
    ))
  let assert Ok(b) =
    broker.start(broker.Setup(
      store: s,
      team: "T1",
      github: Some(broker.GitHub(config, None)),
      connect: c,
      requester: fn(_) { Ok("U1") },
      ask: fn(_, _) { Nil },
      met: fn(_, _) { Nil },
      install_poll_ms: 20,
    ))
  // Not connected, nobody connects: no.
  let assert False = broker.await(b, "U1", Connect(None), 100)
  let done = process.new_subject()
  process.spawn(fn() {
    process.send(done, broker.await(b, "U1", Connect(None), 10_000))
  })
  process.sleep(50)
  process.send(c, connect.Connect("U1", None))
  let assert Ok(True) = process.receive(done, 8000)
  // Already connected: at once.
  let assert True = broker.await(b, "U1", Connect(None), 1000)
  let assert Ok(access) = broker.thread(b, "k")
  let assert Ok(AsPerson("octo", "ghu_a")) = access.credential(None, Read)
  store.close(s)
}

/// Someone else who connects from a thread's ask stands in for its
/// requester: the waiting request goes ahead, as them, and the ask is met.
pub fn a_stand_in_unblocks_the_thread_test() {
  let s = fresh_store()
  let seen = process.new_subject()
  let config =
    fake(seen, fn(path) {
      case path {
        "/login/device/code" -> #(200, code_body)
        "/login/oauth/access_token" -> #(200, granted_body)
        _ -> #(200, "{\"login\":\"octo\"}")
      }
    })
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url("http://127.0.0.1:1")
  let assert Ok(c) =
    connect.start(connect.Setup(
      workspace: workspace.new(
        team: "T1",
        bot_user: "UBOT",
        client:,
        token: "xoxb-test",
      ),
      store: s,
      github: Some(config),
    ))
  let met = process.new_subject()
  let assert Ok(b) =
    broker.start(broker.Setup(
      store: s,
      team: "T1",
      github: Some(broker.GitHub(config, None)),
      connect: c,
      requester: fn(_) { Ok("U1") },
      ask: fn(_, _) { Nil },
      met: fn(key, need) { process.send(met, #(key, need)) },
      install_poll_ms: 20,
    ))
  let assert Ok(access) = broker.thread(b, "k")
  let assert Error(Connect(None)) = access.credential(None, Push)
  access.ask(Connect(None))
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, access.await(Connect(None), 10_000)) })
  process.sleep(50)
  // U2, not the requester, presses Connect on the ask and connects.
  broker.vouch(b, "k", "U2")
  process.send(c, connect.Connect("U2", None))
  let assert Ok(True) = process.receive(done, 8000)
  let assert Ok(#("k", Connect(None))) = process.receive(met, 1000)
  let assert Ok(AsPerson("octo", "ghu_a")) = access.credential(None, Push)
  // Another thread still goes as its own requester.
  let assert Ok(other) = broker.thread(b, "k2")
  let assert Error(Connect(None)) = other.credential(None, Push)
  // Once the thread's agent stops, so does the stand-in.
  broker.forget(b, "k")
  let assert Error(Connect(None)) = access.credential(None, Push)
  store.close(s)
}

/// A broker on a GitHub that grants every connection, whose threads work
/// for whoever `requester` holds, telling `met` of met asks.
fn start_granting(
  s: store.Store,
  requester: Subject(Holder),
  met: Subject(#(String, broker.Need)),
) -> #(broker.Broker, Subject(connect.Message)) {
  let config =
    fake(process.new_subject(), fn(path) {
      case path {
        "/login/device/code" -> #(200, code_body)
        "/login/oauth/access_token" -> #(200, granted_body)
        _ -> #(200, "{\"login\":\"octo\"}")
      }
    })
  let assert Ok(client) =
    slackline.new("xoxb-test") |> slackline.with_base_url("http://127.0.0.1:1")
  let assert Ok(c) =
    connect.start(connect.Setup(
      workspace: workspace.new(
        team: "T1",
        bot_user: "UBOT",
        client:,
        token: "xoxb-test",
      ),
      store: s,
      github: Some(config),
    ))
  let assert Ok(b) =
    broker.start(broker.Setup(
      store: s,
      team: "T1",
      github: Some(broker.GitHub(config, None)),
      connect: c,
      requester: fn(_) { Ok(get(requester)) },
      ask: fn(_, _) { Nil },
      met: fn(key, need) { process.send(met, #(key, need)) },
      install_poll_ms: 20,
    ))
  #(b, c)
}

type Holder {
  Get(reply: Subject(String))
  Set(value: String)
}

/// A value other processes can read and change.
fn holder(value: String) -> Subject(Holder) {
  let ready = process.new_subject()
  process.spawn(fn() {
    let inbox = process.new_subject()
    process.send(ready, inbox)
    hold(inbox, value)
  })
  let assert Ok(inbox) = process.receive(ready, 1000)
  inbox
}

fn hold(inbox: Subject(Holder), value: String) -> Nil {
  case process.receive_forever(inbox) {
    Get(reply) -> {
      process.send(reply, value)
      hold(inbox, value)
    }
    Set(value) -> hold(inbox, value)
  }
}

fn get(holder: Subject(Holder)) -> String {
  process.call(holder, 1000, Get)
}

fn connect_with_login(s: store.Store, user: String, login: String) -> Nil {
  let assert Ok(Nil) =
    accounts.put(
      s,
      accounts.Account(
        "T1",
        user,
        login,
        github.Tokens("ghu_" <> login, 0, "", 0),
        100,
      ),
    )
  Nil
}

/// A stand-in is for the requester whose ask they answered: a later
/// requester in the same thread goes as themselves.
pub fn a_stand_in_is_only_for_its_requester_test() {
  let s = fresh_store()
  let requester = holder("U1")
  let #(b, _) = start_granting(s, requester, process.new_subject())
  let assert Ok(first) = broker.thread(b, "k")
  first.ask(Connect(None))
  broker.vouch(b, "k", "U2")
  connect_with_login(s, "U2", "two")
  let assert Ok(AsPerson("two", _)) = first.credential(None, Push)
  process.send(requester, Set("U3"))
  let assert Ok(later) = broker.thread(b, "k")
  let assert Error(Connect(None)) = later.credential(None, Push)
  let assert False = later.await(Connect(None), 100)
  store.close(s)
}

/// A stand-in who disconnects no longer stands in, and a wait for the
/// thread waits again.
pub fn a_disconnected_stand_in_no_longer_applies_test() {
  let s = fresh_store()
  let #(b, _) = start_granting(s, holder("U1"), process.new_subject())
  let assert Ok(access) = broker.thread(b, "k")
  access.ask(Connect(None))
  broker.vouch(b, "k", "U2")
  connect_with_login(s, "U2", "two")
  let assert True = access.await(Connect(None), 1000)
  let assert Ok(AsPerson("two", _)) = access.credential(None, Push)
  let assert Ok(Nil) = accounts.delete_connection(s, "T1", "U2", 100)
  let assert Error(Connect(None)) = access.credential(None, Push)
  let started = sys.monotonic_ms()
  let assert False = access.await(Connect(None), 200)
  let assert True = sys.monotonic_ms() - started >= 200
  store.close(s)
}

/// An ask is met when the connection comes, even after the request that
/// asked stopped waiting.
pub fn an_ask_is_met_after_its_wait_timed_out_test() {
  let s = fresh_store()
  let met = process.new_subject()
  let #(b, c) = start_granting(s, holder("U1"), met)
  let assert Ok(access) = broker.thread(b, "k")
  access.ask(Connect(None))
  let assert False = access.await(Connect(None), 100)
  let assert Error(Nil) = process.receive(met, 0)
  process.send(c, connect.Connect("U1", None))
  let assert Ok(#("k", Connect(None))) = process.receive(met, 8000)
  store.close(s)
}

/// A thread with nobody to work for still asks, and a stand-in meets it.
pub fn a_thread_without_a_requester_takes_a_stand_in_test() {
  let s = fresh_store()
  let met = process.new_subject()
  let #(b, _) = start_granting(s, holder(""), met)
  let assert Ok(access) = broker.thread(b, "k")
  let assert Error(Connect(None)) = access.credential(None, Push)
  access.ask(Connect(None))
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, access.await(Connect(None), 5000)) })
  process.sleep(50)
  connect_with_login(s, "U2", "two")
  broker.vouch(b, "k", "U2")
  let assert Ok(True) = process.receive(done, 2000)
  let assert Ok(#("k", Connect(None))) = process.receive(met, 1000)
  let assert Ok(AsPerson("two", _)) = access.credential(None, Push)
  store.close(s)
}

/// Writes go only as a person, and only once they've allowed them in the
/// thread: for that thread and that person alone, until its agent stops.
pub fn writes_need_the_thread_unlocked_test() {
  let s = fresh_store()
  let requester = holder("U1")
  let met = process.new_subject()
  let #(b, _) = start_granting(s, requester, met)
  let assert Ok(access) = broker.thread(b, "k")
  let assert Error(Connect(Some(_))) = access.credential(Some(hyper()), Write)
  connect_with_login(s, "U1", "one")
  let assert Error(Unlock(Some(_), "U1")) =
    access.credential(Some(hyper()), Write)
  // Reads and pushes don't wait on it.
  let assert Ok(AsPerson("one", _)) = access.credential(None, Push)
  access.ask(Unlock(None, "U1"))
  let assert True = broker.unlocking(b, "k", "U1")
  let assert False = broker.unlocking(b, "k", "U2")
  broker.unlock(b, "k", "U1")
  let assert Ok(#("k", Unlock(None, "U1"))) = process.receive(met, 1000)
  let assert Ok(AsPerson("one", _)) = access.credential(None, Write)
  let assert True = access.await(Unlock(None, "U1"), 100)
  let assert False = broker.unlocking(b, "k", "U1")
  // Another thread asks for itself.
  let assert Ok(other) = broker.thread(b, "k2")
  let assert Error(Unlock(None, "U1")) = other.credential(None, Write)
  // A later requester in the thread needs their own say-so.
  connect_with_login(s, "U3", "three")
  process.send(requester, Set("U3"))
  let assert Ok(later) = broker.thread(b, "k")
  let assert Error(Unlock(None, "U3")) = later.credential(None, Write)
  // Once the agent stops, the unlock goes too.
  broker.forget(b, "k")
  let assert Error(Unlock(None, "U1")) = access.credential(None, Write)
  store.close(s)
}

/// A waiting write goes ahead when the person allows it.
pub fn an_unlock_wakes_the_waiting_write_test() {
  let s = fresh_store()
  let met = process.new_subject()
  let #(b, _) = start_granting(s, holder("U1"), met)
  connect_with_login(s, "U1", "one")
  let assert Ok(access) = broker.thread(b, "k")
  let assert Error(Unlock(None, "U1") as need) = access.credential(None, Write)
  access.ask(need)
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, access.await(need, 5000)) })
  process.sleep(50)
  broker.unlock(b, "k", "U1")
  let assert Ok(True) = process.receive(done, 2000)
  let assert Ok(#("k", Unlock(None, "U1"))) = process.receive(met, 1000)
  let assert Ok(AsPerson("one", _)) = access.credential(None, Write)
  store.close(s)
}

/// Denied, the waiting write wakes but is still locked out, and the ask
/// goes.
pub fn a_refused_unlock_wakes_the_waiting_write_test() {
  let s = fresh_store()
  let met = process.new_subject()
  let #(b, _) = start_granting(s, holder("U1"), met)
  connect_with_login(s, "U1", "one")
  let assert Ok(access) = broker.thread(b, "k")
  let need = Unlock(None, "U1")
  access.ask(need)
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, access.await(need, 5000)) })
  process.sleep(50)
  broker.refuse_unlock(b, "k", "U1")
  let assert Ok(True) = process.receive(done, 2000)
  let assert Ok(#("k", Unlock(None, "U1"))) = process.receive(met, 1000)
  let assert Error(Unlock(None, "U1")) = access.credential(None, Write)
  let assert False = broker.unlocking(b, "k", "U1")
  store.close(s)
}

/// A stand-in's writes need the stand-in's say-so, and only they may give
/// it.
pub fn a_stand_in_unlocks_for_themselves_test() {
  let s = fresh_store()
  let #(b, _) = start_granting(s, holder("U1"), process.new_subject())
  let assert Ok(access) = broker.thread(b, "k")
  access.ask(Connect(None))
  broker.vouch(b, "k", "U2")
  connect_with_login(s, "U2", "two")
  let assert Error(Unlock(None, "U2") as need) = access.credential(None, Write)
  access.ask(need)
  let assert True = broker.unlocking(b, "k", "U2")
  broker.unlock(b, "k", "U2")
  let assert Ok(AsPerson("two", _)) = access.credential(None, Write)
  store.close(s)
}

/// Each person the writes would go as is asked for themselves: answering
/// one ask wakes and meets only that one.
pub fn unlock_asks_are_per_person_test() {
  let s = fresh_store()
  let requester = holder("U1")
  let met = process.new_subject()
  let #(b, _) = start_granting(s, requester, met)
  connect_with_login(s, "U1", "one")
  connect_with_login(s, "U3", "three")
  let assert Ok(first) = broker.thread(b, "k")
  process.send(requester, Set("U3"))
  let assert Ok(second) = broker.thread(b, "k")
  let one = Unlock(None, "U1")
  let three = Unlock(None, "U3")
  first.ask(one)
  second.ask(three)
  let assert True = broker.unlocking(b, "k", "U1")
  let assert True = broker.unlocking(b, "k", "U3")
  let woke = process.new_subject()
  process.spawn(fn() { process.send(woke, #("U1", first.await(one, 3000))) })
  process.spawn(fn() { process.send(woke, #("U3", second.await(three, 3000))) })
  process.sleep(50)
  broker.unlock(b, "k", "U3")
  let assert Ok(#("U3", True)) = process.receive(woke, 1000)
  let assert Ok(#("k", Unlock(None, "U3"))) = process.receive(met, 1000)
  // U1's write still waits, and their ask is still up.
  let assert Error(Nil) = process.receive(woke, 200)
  let assert Error(Nil) = process.receive(met, 0)
  let assert True = broker.unlocking(b, "k", "U1")
  let assert Ok(AsPerson("three", _)) = second.credential(None, Write)
  let assert Error(Unlock(None, "U1")) = first.credential(None, Write)
  broker.refuse_unlock(b, "k", "U1")
  let assert Ok(#("U1", True)) = process.receive(woke, 1000)
  let assert Ok(#("k", Unlock(None, "U1"))) = process.receive(met, 1000)
  store.close(s)
}
