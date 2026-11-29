//// Whose GitHub credentials a request uses, one broker per workspace.
////
//// A request from a thread's sandbox goes as the person whose prompt the
//// agent is on, when they've connected, or as whoever connected from that
//// thread's ask instead; a read nobody connected for goes
//// with the app's own token on a public repo, else with none. Pushes,
//// opening pull requests and other writes only ever go as a person, and
//// a thread's writes only once that person allows them there. What's
//// missing comes back as a `Need`, which the caller can ask for and
//// `await`.
////
//// The broker keeps people's tokens fresh. A token about to expire is
//// refreshed by one process per person while everyone asking for it waits,
//// and a refresh GitHub refuses ends the connection.

import crushling/github.{type Tokens}
import crushling/github/app.{type App}
import crushling/github/connect
import crushling/github/repo.{type Repo}
import crushling/store.{type Store}
import crushling/store/github as accounts
import crushling/sys
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}

/// The GitHub App people connect through, and its own key when known.
pub type GitHub {
  GitHub(config: github.Config, app: Option(App))
}

/// What a credential is for.
pub type Purpose {
  Read
  Push
  OpenPr
  /// Comments, issues, reviews and the like, once the thread is unlocked.
  Write
}

pub type Credential {
  AsPerson(login: String, token: String)
  /// The app's installation token, only ever for a public repo.
  AsApp(token: String)
  Anonymous
}

/// What stands between a request and GitHub.
pub type Need {
  /// The person's GitHub connection, to reach `repo` (if known) as them.
  Connect(repo: Option(Repo))
  /// The GitHub App on the account `repo` belongs to.
  Install(repo: Repo)
  /// Nothing anyone can give: a token couldn't be had just now.
  Unavailable(reason: String)
  /// Slack user `user`'s say-so for writes as them in the thread.
  Unlock(repo: Option(Repo), user: String)
}

/// What an ask is for: a thread has at most one up for each.
pub type Asking {
  Connecting
  Installing(repo: Repo)
  /// Writes as `user`: each person the writes would go as has their own.
  Unlocking(user: String)
}

/// What `need` asks for, if anyone can give it.
pub fn asking(need: Need) -> Result(Asking, Nil) {
  case need {
    Connect(..) -> Ok(Connecting)
    Install(repo:) -> Ok(Installing(repo))
    Unlock(user:, ..) -> Ok(Unlocking(user))
    Unavailable(..) -> Error(Nil)
  }
}

pub type Setup {
  Setup(
    store: Store,
    team: String,
    github: Option(GitHub),
    /// Told when a connection lapses, and told of every change.
    connect: Subject(connect.Message),
    /// The Slack user thread `key`'s agent works for, "" for nobody.
    requester: fn(String) -> Result(String, String),
    /// Ask, publicly in thread `key`, for what a request needs.
    ask: fn(String, Need) -> Nil,
    /// Thread `key`'s asked `need` was met: its ask has done its job.
    met: fn(String, Need) -> Nil,
    /// How often an awaited install is looked for.
    install_poll_ms: Int,
  )
}

pub opaque type Broker {
  Broker(subject: Subject(Message), setup: Setup)
}

/// What a request from one thread can get, bound to the person it works
/// for at the time: functions, so the route can be tested without a broker.
pub type Access {
  Access(
    credential: fn(Option(Repo), Purpose) -> Result(Credential, Need),
    /// When GitHub refused a request made with a credential for want of
    /// access, what would help, if anything; else GitHub's answer stands.
    refused: fn(Credential, Option(Repo)) -> Option(Need),
    ask: fn(Need) -> Nil,
    /// Wait up to the given ms for a need to be met.
    await: fn(Need, Int) -> Bool,
  )
}

pub const default_install_poll_ms = 2000

/// How long a token may take, a refresh with GitHub included.
const person_ms = 30_000

type Person =
  Result(Option(#(String, String)), String)

type Waited {
  /// A connection for thread `key`'s `requester`: theirs, or a stand-in's.
  ForConnection(key: String, requester: String)
  ForInstall(repo: Repo)
  /// Thread `key`'s unlock for `user`, or its refusal.
  ForUnlock(key: String, user: String)
}

/// Someone who connected from a thread's ask, for that ask's requester.
type StandIn {
  StandIn(requester: String, user: String)
}

/// An ask that is up, for whom, and what it asked.
type Asked {
  Asked(requester: String, need: Need)
}

type Refreshed {
  Fresh(login: String, token: String)
  /// The connection changed meanwhile; look again.
  Moved
  Lapse(why: String, connected_at: Int)
  Trouble(reason: String)
}

type Message {
  /// `user`'s token; for thread `key`, its stand-in's when it applies.
  PersonOf(key: Option(String), user: String, reply: Subject(Person))
  RefreshDone(user: String, outcome: Refreshed)
  RefresherDown(process.Down)
  Wait(waited: Waited, reply: Subject(Nil))
  Unwait(waited: Waited, reply: Subject(Nil))
  Changed(connect.Event)
  InstallSeen(repo: Repo)
  Ask(key: String, requester: String, need: Need)
  /// `user` pressed Connect on thread `key`'s ask.
  Vouch(key: String, user: String)
  /// `user` stands in for `requester` in thread `key`.
  Stood(key: String, requester: String, user: String)
  /// Who thread `key`'s writes for `user` go as, and whether it's unlocked
  /// for them; `scoped` when the thread's stand-in applies.
  UnlockOf(
    key: String,
    user: String,
    scoped: Bool,
    reply: Subject(#(String, Bool)),
  )
  /// Whether thread `key` has an unlock ask up for `user`.
  AskedUnlock(key: String, user: String, reply: Subject(Bool))
  Unlocked(key: String, user: String)
  UnlockRefused(key: String, user: String)
  Forget(key: String)
}

type State {
  State(
    setup: Setup,
    self: Subject(Message),
    /// Who waits on each person's refresh, and its process.
    refreshing: Dict(String, List(Subject(Person))),
    refreshers: Dict(Pid, String),
    /// Requests awaiting a need, by what they wait on.
    waiters: Dict(Waited, List(Subject(Nil))),
    /// One process per awaited install, looking for it.
    watchers: Dict(Repo, Pid),
    /// Who a thread's requests go as instead of its requester, by key.
    stand_ins: Dict(String, StandIn),
    /// The asks up, by thread key and what they ask for.
    asked: Dict(#(String, Asking), Asked),
    /// Who each thread's writes are unlocked for, by key and Slack user.
    unlocks: Set(#(String, String)),
  )
}

pub fn start(setup: Setup) -> Result(Broker, actor.StartError) {
  actor.new_with_initialiser(1000, fn(self) {
    let changes = process.new_subject()
    process.send(setup.connect, connect.Subscribe(changes))
    State(
      setup:,
      self:,
      refreshing: dict.new(),
      refreshers: dict.new(),
      waiters: dict.new(),
      watchers: dict.new(),
      stand_ins: dict.new(),
      asked: dict.new(),
      unlocks: set.new(),
    )
    |> actor.initialised
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_map(changes, Changed)
      |> process.select_monitors(RefresherDown),
    )
    |> actor.returning(Broker(self, setup))
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

/// The credential `requester` (a Slack user, "" for nobody) has for
/// `purpose` on `repo`. `key` names the thread asking, for the log.
pub fn credential(
  broker: Broker,
  key: String,
  requester: String,
  repo: Option(Repo),
  purpose: Purpose,
) -> Result(Credential, Need) {
  credential_of(broker, key, False, requester, repo, purpose)
}

/// `credential`, with thread `key`'s stand-in when `scoped`.
fn credential_of(
  broker: Broker,
  key: String,
  scoped: Bool,
  requester: String,
  repo: Option(Repo),
  purpose: Purpose,
) -> Result(Credential, Need) {
  let thread = case scoped {
    True -> Some(key)
    False -> None
  }
  let trouble = fn(reason) {
    sys.warn("crushling: GitHub for " <> key <> ": " <> reason)
    Unavailable(reason)
  }
  use person <- result.try(
    person(broker, thread, requester) |> result.map_error(trouble),
  )
  case person, purpose, repo {
    Some(#(login, token)), Write, _ ->
      case unlocked(broker, key, requester, scoped) {
        Ok(#(_, True)) -> Ok(AsPerson(login, token))
        Ok(#(user, False)) -> Error(Unlock(repo, user))
        Error(Nil) -> Error(trouble("the broker took too long"))
      }
    Some(#(login, token)), _, _ -> Ok(AsPerson(login, token))
    None, Read, Some(repo) ->
      Ok(case app_of(broker) {
        Some(app) ->
          app.token(app, repo) |> option.map(AsApp) |> option.unwrap(Anonymous)
        None -> Anonymous
      })
    None, Read, None -> Ok(Anonymous)
    None, Push, _ | None, OpenPr, _ | None, Write, _ -> Error(Connect(repo))
  }
}

fn unlocked(
  broker: Broker,
  key: String,
  user: String,
  scoped: Bool,
) -> Result(#(String, Bool), Nil) {
  let reply = process.new_subject()
  process.send(broker.subject, UnlockOf(key, user, scoped, reply))
  process.receive(reply, person_ms)
}

/// What would help after GitHub refused a request made with `credential`:
/// a connection, unless it was already a person's; then the app, where it
/// isn't installed. None when GitHub's answer is simply so.
pub fn refused(
  broker: Broker,
  credential: Credential,
  repo: Option(Repo),
) -> Option(Need) {
  case credential, repo, app_of(broker) {
    AsPerson(..), Some(repo), Some(app) ->
      case app.installed(app, repo) {
        Ok(False) -> Some(Install(repo))
        _ -> None
      }
    AsPerson(..), _, _ -> None
    _, _, _ -> Some(Connect(repo))
  }
}

/// Wait up to `timeout_ms` for `need` to be met for `requester`: True once
/// it is. Met needs are told by subscription, not looked for.
pub fn await(
  broker: Broker,
  requester: String,
  need: Need,
  timeout_ms: Int,
) -> Bool {
  await_for(broker, "", requester, need, timeout_ms)
}

fn await_for(
  broker: Broker,
  key: String,
  requester: String,
  need: Need,
  timeout_ms: Int,
) -> Bool {
  let waited = case need {
    Connect(_) -> Ok(ForConnection(key, requester))
    Install(repo) -> Ok(ForInstall(repo))
    Unlock(user:, ..) -> Ok(ForUnlock(key, user))
    Unavailable(_) -> Error(Nil)
  }
  case waited {
    Error(Nil) -> False
    Ok(waited) -> {
      let reply = process.new_subject()
      process.send(broker.subject, Wait(waited, reply))
      case process.receive(reply, timeout_ms) {
        Ok(Nil) -> True
        Error(Nil) -> {
          process.send(broker.subject, Unwait(waited, reply))
          False
        }
      }
    }
  }
}

/// Where the app is installed, and how to install it elsewhere.
pub fn accounts(broker: Broker) -> Option(github.Accounts) {
  app_of(broker) |> option.then(app.accounts)
}

/// What thread `key` can get, as the person its agent works for now.
pub fn thread(broker: Broker, key: String) -> Result(Access, String) {
  use requester <- result.map(broker.setup.requester(key))
  Access(
    credential: fn(repo, purpose) {
      credential_of(broker, key, True, requester, repo, purpose)
    },
    refused: fn(credential, repo) { refused(broker, credential, repo) },
    ask: fn(need) { process.send(broker.subject, Ask(key, requester, need)) },
    await: fn(need, timeout_ms) {
      await_for(broker, key, requester, need, timeout_ms)
    },
  )
}

/// Let `user`, who pressed Connect on thread `key`'s ask, stand in for its
/// requester while they're connected.
pub fn vouch(broker: Broker, key: String, user: String) -> Nil {
  process.send(broker.subject, Vouch(key, user))
}

/// Whether thread `key` has an ask up for writes as `user`, which only
/// they may answer.
pub fn unlocking(broker: Broker, key: String, user: String) -> Bool {
  let reply = process.new_subject()
  process.send(broker.subject, AskedUnlock(key, user, reply))
  process.receive(reply, person_ms) |> result.unwrap(False)
}

/// Let thread `key`'s writes go as `user` until its agent stops.
pub fn unlock(broker: Broker, key: String, user: String) -> Nil {
  process.send(broker.subject, Unlocked(key, user))
}

/// Turn down thread `key`'s ask for writes as `user`: whatever waited on
/// it is refused.
pub fn refuse_unlock(broker: Broker, key: String, user: String) -> Nil {
  process.send(broker.subject, UnlockRefused(key, user))
}

/// Forget thread `key`'s stand-in, asks and unlocks: its agent stopped.
pub fn forget(broker: Broker, key: String) -> Nil {
  process.send(broker.subject, Forget(key))
}

fn app_of(broker: Broker) -> Option(App) {
  broker.setup.github |> option.then(fn(github) { github.app })
}

/// A person's login and current token, None when they haven't connected;
/// for thread `key`, its stand-in's instead when one applies.
fn person(broker: Broker, key: Option(String), user: String) -> Person {
  case key, user, broker.setup.github {
    _, _, None | None, "", _ -> Ok(None)
    _, _, Some(_) -> {
      let reply = process.new_subject()
      process.send(broker.subject, PersonOf(key, user, reply))
      process.receive(reply, person_ms)
      |> result.unwrap(Error("GitHub took too long"))
    }
  }
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  actor.continue(case message {
    PersonOf(key, user, reply) -> {
      let user = case key {
        Some(key) -> acting(state, key, user)
        None -> user
      }
      case user {
        "" -> {
          process.send(reply, Ok(None))
          state
        }
        user -> person_of(state, user, reply)
      }
    }
    RefreshDone(user, outcome) -> {
      let waiting = dict.get(state.refreshing, user) |> result.unwrap([])
      let state =
        State(..state, refreshing: dict.delete(state.refreshing, user))
      case outcome {
        Fresh(login, token) -> {
          list.each(waiting, process.send(_, Ok(Some(#(login, token)))))
          state
        }
        Trouble(reason) -> {
          list.each(waiting, process.send(_, Error(reason)))
          state
        }
        Lapse(why, connected_at) -> {
          lapse(state, user, why, connected_at)
          list.each(waiting, process.send(_, Ok(None)))
          state
        }
        Moved ->
          list.fold(waiting, state, fn(state, reply) {
            person_of(state, user, reply)
          })
      }
    }
    RefresherDown(process.ProcessDown(pid:, reason:, ..)) ->
      case dict.get(state.refreshers, pid) {
        Error(Nil) -> state
        Ok(user) -> {
          let state =
            State(..state, refreshers: dict.delete(state.refreshers, pid))
          case reason, dict.get(state.refreshing, user) {
            process.Normal, _ | _, Error(Nil) -> state
            _, Ok(waiting) -> {
              sys.warn(
                "crushling: refreshing GitHub for " <> user <> " crashed",
              )
              list.each(waiting, process.send(_, Error("the refresh crashed")))
              State(..state, refreshing: dict.delete(state.refreshing, user))
            }
          }
        }
      }
    RefresherDown(_) -> state
    Wait(waited, reply) -> wait(state, waited, reply)
    Unwait(waited, reply) -> {
      let left =
        dict.get(state.waiters, waited)
        |> result.unwrap([])
        |> list.filter(fn(other) { other != reply })
      settle_waiters(state, waited, left)
    }
    Changed(connect.ConnectionChanged(user:, ..)) ->
      case connected(state, user) {
        False -> state
        True ->
          connections_met(state, fn(key, requester) {
            requester == user
            || dict.get(state.stand_ins, key) == Ok(StandIn(requester, user))
          })
      }
    Ask(key, requester, need) ->
      case asking(need) {
        Error(Nil) -> state
        Ok(asking) -> {
          state.setup.ask(key, need)
          State(
            ..state,
            asked: dict.insert(
              state.asked,
              #(key, asking),
              Asked(requester, need),
            ),
          )
        }
      }
    Vouch(key, user) ->
      case dict.get(state.asked, #(key, Connecting)) {
        Ok(Asked(requester:, ..)) -> stood(state, key, requester, user)
        // No connection ask up: whose the thread is now is looked up.
        Error(Nil) -> {
          let State(setup:, self:, ..) = state
          process.spawn_unlinked(fn() {
            case setup.requester(key) {
              Ok(requester) -> process.send(self, Stood(key, requester, user))
              Error(reason) ->
                sys.warn("crushling: standing in for " <> key <> ": " <> reason)
            }
          })
          state
        }
      }
    Stood(key, requester, user) -> stood(state, key, requester, user)
    UnlockOf(key, user, scoped, reply) -> {
      let user = case scoped {
        True -> acting(state, key, user)
        False -> user
      }
      process.send(reply, #(user, set.contains(state.unlocks, #(key, user))))
      state
    }
    AskedUnlock(key, user, reply) -> {
      process.send(reply, dict.has_key(state.asked, #(key, Unlocking(user))))
      state
    }
    Unlocked(key, user) ->
      State(..state, unlocks: set.insert(state.unlocks, #(key, user)))
      |> unlock_answered(key, user)
    UnlockRefused(key, user) -> unlock_answered(state, key, user)
    Forget(key) ->
      State(
        ..state,
        stand_ins: dict.delete(state.stand_ins, key),
        asked: dict.filter(state.asked, fn(asked, _) { asked.0 != key }),
        unlocks: set.filter(state.unlocks, fn(unlock) { unlock.0 != key }),
      )
    InstallSeen(repo) -> {
      let state = State(..state, watchers: dict.delete(state.watchers, repo))
      let waited = ForInstall(repo)
      wake(state, waited, dict.get(state.waiters, waited) |> result.unwrap([]))
      |> meet(fn(_, asking, _) { asking == Installing(repo) })
    }
  })
}

fn person_of(state: State, user: String, reply: Subject(Person)) -> State {
  let setup = state.setup
  case dict.get(state.refreshing, user), setup.github {
    Ok(waiting), _ ->
      State(
        ..state,
        refreshing: dict.insert(state.refreshing, user, [reply, ..waiting]),
      )
    _, None -> {
      process.send(reply, Ok(None))
      state
    }
    Error(Nil), Some(github) ->
      case accounts.get(setup.store, setup.team, user) {
        Error(reason) -> {
          process.send(reply, Error(reason))
          state
        }
        Ok(None) -> {
          process.send(reply, Ok(None))
          state
        }
        Ok(Some(account)) -> {
          let now = sys.now()
          case
            github.stale(account.tokens, now),
            github.lapsed(account.tokens, now)
          {
            False, _ -> {
              process.send(
                reply,
                Ok(Some(#(account.login, account.tokens.access))),
              )
              state
            }
            True, True -> {
              lapse(state, user, "it expired", account.connected_at)
              process.send(reply, Ok(None))
              state
            }
            True, False -> {
              let refresher = refresh(state, github.config, account)
              let _ = process.monitor(refresher)
              State(
                ..state,
                refreshing: dict.insert(state.refreshing, user, [reply]),
                refreshers: dict.insert(state.refreshers, refresher, user),
              )
            }
          }
        }
      }
  }
}

/// Refresh off the actor; the store only takes the new tokens if the
/// connection is still the one they came from.
fn refresh(
  state: State,
  config: github.Config,
  account: accounts.Account,
) -> Pid {
  let State(setup:, self:, ..) = state
  process.spawn_unlinked(fn() {
    let outcome = case github.refresh(config, account.tokens, sys.now()) {
      Ok(tokens) -> saved(setup, account, tokens)
      Error(github.Refused(reason)) -> Lapse(reason, account.connected_at)
      Error(github.Unreachable(reason)) -> Trouble(reason)
    }
    process.send(self, RefreshDone(account.user, outcome))
  })
}

fn saved(setup: Setup, account: accounts.Account, tokens: Tokens) -> Refreshed {
  case
    accounts.replace_tokens(
      setup.store,
      setup.team,
      account.user,
      account.connected_at,
      tokens,
    )
  {
    Ok(True) -> Fresh(account.login, tokens.access)
    Ok(False) -> Moved
    Error(reason) -> Trouble(reason)
  }
}

/// Forget a connection GitHub no longer honours, and have the Home say so.
fn lapse(state: State, user: String, why: String, connected_at: Int) -> Nil {
  sys.warn("crushling: GitHub connection of " <> user <> " lapsed: " <> why)
  let setup = state.setup
  case accounts.delete_connection(setup.store, setup.team, user, connected_at) {
    Ok(Nil) -> Nil
    Error(reason) ->
      sys.warn(
        "crushling: forgetting the lapsed GitHub connection of "
        <> user
        <> ": "
        <> reason,
      )
  }
  process.send(setup.connect, connect.Lapsed(user))
}

fn connected(state: State, user: String) -> Bool {
  case user {
    "" -> False
    user ->
      case accounts.get(state.setup.store, state.setup.team, user) {
        Ok(Some(_)) -> True
        _ -> False
      }
  }
}

/// Who thread `key`'s requests for `requester` go as: its stand-in for
/// them while connected, else `requester`.
fn acting(state: State, key: String, requester: String) -> String {
  case dict.get(state.stand_ins, key) {
    Ok(StandIn(requester: stood_for, user:)) if stood_for == requester ->
      case connected(state, user) {
        True -> user
        False -> requester
      }
    _ -> requester
  }
}

/// Whether thread `key`'s `requester` has a connection, theirs or a
/// stand-in's.
fn connection_met(state: State, key: String, requester: String) -> Bool {
  connected(state, requester) || acting(state, key, requester) != requester
}

fn wait(state: State, waited: Waited, reply: Subject(Nil)) -> State {
  let waiting = dict.get(state.waiters, waited) |> result.unwrap([])
  case waited {
    // Connected between being refused and waiting: nothing to wait for.
    ForConnection(key:, requester:) ->
      case connection_met(state, key, requester) {
        True -> {
          process.send(reply, Nil)
          meet(state, fn(asked_key, asking, asked_for) {
            asked_key == key && asking == Connecting && asked_for == requester
          })
        }
        False ->
          State(
            ..state,
            waiters: dict.insert(state.waiters, waited, [reply, ..waiting]),
          )
      }
    ForInstall(repo) -> {
      let watchers = case dict.get(state.watchers, repo), app_of_setup(state) {
        Ok(_), _ | _, None -> state.watchers
        Error(Nil), Some(app) ->
          dict.insert(
            state.watchers,
            repo,
            watch(app, repo, state.self, state.setup.install_poll_ms),
          )
      }
      State(
        ..state,
        watchers:,
        waiters: dict.insert(state.waiters, waited, [reply, ..waiting]),
      )
    }
    // Unlocked between being refused and waiting.
    ForUnlock(key:, user:) ->
      case set.contains(state.unlocks, #(key, user)) {
        True -> {
          process.send(reply, Nil)
          state
        }
        False ->
          State(
            ..state,
            waiters: dict.insert(state.waiters, waited, [reply, ..waiting]),
          )
      }
  }
}

fn app_of_setup(state: State) -> Option(App) {
  state.setup.github |> option.then(fn(github) { github.app })
}

/// Look for an install every `every_ms`; there's no hook to say so.
fn watch(app: App, repo: Repo, broker: Subject(Message), every_ms: Int) -> Pid {
  process.spawn_unlinked(fn() { watching(app, repo, broker, every_ms) })
}

fn watching(app: App, repo: Repo, broker: Subject(Message), every_ms: Int) {
  process.sleep(every_ms)
  case app.installed(app, repo) {
    Ok(True) -> process.send(broker, InstallSeen(repo))
    _ -> watching(app, repo, broker, every_ms)
  }
}

fn wake(state: State, waited: Waited, waiting: List(Subject(Nil))) -> State {
  list.each(waiting, process.send(_, Nil))
  settle_waiters(state, waited, [])
}

/// Keep who still waits on `waited`; with nobody left, stop looking.
fn settle_waiters(
  state: State,
  waited: Waited,
  left: List(Subject(Nil)),
) -> State {
  case left, waited {
    [], ForInstall(repo) -> {
      case dict.get(state.watchers, repo) {
        Ok(watcher) -> process.kill(watcher)
        Error(Nil) -> Nil
      }
      State(
        ..state,
        waiters: dict.delete(state.waiters, waited),
        watchers: dict.delete(state.watchers, repo),
      )
    }
    [], ForConnection(..) | [], ForUnlock(..) ->
      State(..state, waiters: dict.delete(state.waiters, waited))
    left, _ -> State(..state, waiters: dict.insert(state.waiters, waited, left))
  }
}

/// `user` stands in for `requester` in thread `key`; if they're connected,
/// whoever waited on a connection for it goes ahead.
fn stood(state: State, key: String, requester: String, user: String) -> State {
  let state =
    State(
      ..state,
      stand_ins: dict.insert(state.stand_ins, key, StandIn(requester, user)),
    )
  case connected(state, user) {
    False -> state
    True ->
      connections_met(state, fn(waiting_key, waiting_for) {
        waiting_key == key && waiting_for == requester
      })
  }
}

/// Wake the connection waits, and meet the connection asks, that `met`
/// says are met, by thread key and requester.
fn connections_met(state: State, met: fn(String, String) -> Bool) -> State {
  dict.fold(state.waiters, state, fn(state, waited, waiting) {
    case waited {
      ForConnection(key:, requester:) ->
        case met(key, requester) {
          True -> wake(state, waited, waiting)
          False -> state
        }
      ForInstall(..) | ForUnlock(..) -> state
    }
  })
  |> meet(fn(key, asking, requester) {
    asking == Connecting && met(key, requester)
  })
}

/// Thread `key`'s ask for writes as `user` was answered: whoever waited on
/// it looks again, and the ask goes.
fn unlock_answered(state: State, key: String, user: String) -> State {
  let waited = ForUnlock(key, user)
  wake(state, waited, dict.get(state.waiters, waited) |> result.unwrap([]))
  |> meet(fn(asked_key, asking, _) {
    asked_key == key && asking == Unlocking(user)
  })
}

/// Tell of every ask `matches` picks, by thread key, what it asks and for
/// whom, that it was met, and forget it.
fn meet(state: State, matches: fn(String, Asking, String) -> Bool) -> State {
  let #(met, left) =
    dict.to_list(state.asked)
    |> list.partition(fn(pair) {
      let #(#(key, asking), Asked(requester:, ..)) = pair
      matches(key, asking, requester)
    })
  list.each(met, fn(pair) {
    let #(#(key, _), Asked(need:, ..)) = pair
    state.setup.met(key, need)
  })
  State(..state, asked: dict.from_list(left))
}
